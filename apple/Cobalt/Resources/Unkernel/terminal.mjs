import { Terminal } from "./vendor/xterm.mjs";
import { FitAddon } from "./vendor/xterm-addon-fit.mjs";

const FONT_MIN = 10;
const FONT_MAX = 18;
const FONT_DEFAULT = 13;
const RESIZE_DEBOUNCE_MS = 50;
const MAX_RECONNECT_ATTEMPTS = 8;

const CAPYSTORE_THEME = {
  background: "#000000",
  foreground: "#e8e8ec",
  cursor: "#34d399",
  cursorAccent: "#000000",
  selectionBackground: "rgba(52, 211, 153, 0.28)",
  selectionForeground: "#ffffff",
  selectionInactiveBackground: "rgba(255, 255, 255, 0.14)",
  black: "#191919",
  red: "#ff5c6c",
  green: "#34d399",
  yellow: "#f0b44c",
  blue: "#2f8af9",
  magenta: "#b69cff",
  cyan: "#56d4dd",
  white: "#e8e8ec",
  brightBlack: "#6e6e75",
  brightRed: "#ff808c",
  brightGreen: "#6ee7b7",
  brightYellow: "#f7ca77",
  brightBlue: "#6bb0ff",
  brightMagenta: "#d0beff",
  brightCyan: "#89e5ec",
  brightWhite: "#ffffff",
};

const CONTROL_SEQUENCES = {
  SIGINT: "\x03",
  INT: "\x03",
  "CTRL+C": "\x03",
  EOF: "\x04",
  EOT: "\x04",
  "CTRL+D": "\x04",
  SIGTSTP: "\x1a",
  TSTP: "\x1a",
  "CTRL+Z": "\x1a",
  SIGQUIT: "\x1c",
  QUIT: "\x1c",
  ESC: "\x1b",
  ESCAPE: "\x1b",
  TAB: "\t",
  ENTER: "\r",
  RETURN: "\r",
  BACKSPACE: "\x7f",
  "CTRL+A": "\x01",
  "CTRL+E": "\x05",
  "CTRL+K": "\x0b",
  "CTRL+L": "\x0c",
  "CTRL+R": "\x12",
  "CTRL+U": "\x15",
  "CTRL+W": "\x17",
  UP: "\x1b[A",
  ARROW_UP: "\x1b[A",
  DOWN: "\x1b[B",
  ARROW_DOWN: "\x1b[B",
  RIGHT: "\x1b[C",
  ARROW_RIGHT: "\x1b[C",
  LEFT: "\x1b[D",
  ARROW_LEFT: "\x1b[D",
  HOME: "\x1b[H",
  END: "\x1b[F",
  PGUP: "\x1b[5~",
  PAGE_UP: "\x1b[5~",
  PGDN: "\x1b[6~",
  PAGE_DOWN: "\x1b[6~",
};

const PROCESS_SIGNALS = new Set([
  "SIGTERM",
  "TERM",
  "SIGHUP",
  "HUP",
  "SIGKILL",
  "KILL",
]);

const params = new URLSearchParams(window.location.search);
const WS_ORIGIN = window.location.origin.replace(/^http/i, "ws");

function resolveToken() {
  const q = params.get("t");
  if (q) return q;
  const m = window.location.pathname.match(/^\/t\/([^/]+)\//);
  return m ? decodeURIComponent(m[1]) : "";
}

function clampFontSize(px) {
  const n = Number(px);
  if (!Number.isFinite(n)) return FONT_DEFAULT;
  return Math.max(FONT_MIN, Math.min(FONT_MAX, Math.round(n * 2) / 2));
}

function base64ToBytes(b64) {
  if (!b64) return new Uint8Array(0);
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) {
    out[i] = bin.charCodeAt(i);
  }
  return out;
}

const TOKEN = resolveToken();
const encoder = new TextEncoder();

const hostEl = document.getElementById("terminal-host");
const statusPillEl = document.getElementById("status-pill");
const statusLabelEl = document.getElementById("status-label");

let currentSessionId = (params.get("sessionId") || "default").trim() || "default";
let currentFontSize = clampFontSize(params.get("fontSize") ?? FONT_DEFAULT);

let socket = null;
let socketSeq = 0;
let reconnectTimer = null;
let reconnectDelayMs = 250;
let reconnectAttempts = 0;
let sessionEnded = false;
let disposed = false;

let resizeTimer = null;
let lastSentCols = 0;
let lastSentRows = 0;

let ctrlArmed = false;
let onCtrlConsumedCallback = null;

function toControlByte(ch) {
  if (typeof ch !== "string" || ch.length !== 1) return null;
  const code = ch.charCodeAt(0);
  // a-z -> 0x01..0x1A
  if (code >= 0x61 && code <= 0x7a) return code - 0x60;
  // A-Z -> 0x01..0x1A, [ \ ] ^ _ -> 0x1B..0x1F
  if (code >= 0x41 && code <= 0x5f) return code - 0x40;
  return null;
}

function notifyCtrlArmed(armed) {
  try {
    window.webkit?.messageHandlers?.cobaltTermCtrl?.postMessage({ armed: Boolean(armed) });
  } catch {}
}

function consumeCtrl() {
  if (!ctrlArmed) return;
  ctrlArmed = false;
  notifyCtrlArmed(false);
  if (typeof onCtrlConsumedCallback === "function") {
    try {
      onCtrlConsumedCallback();
    } catch {}
  }
}

function setCtrlArmed(armed) {
  ctrlArmed = Boolean(armed);
  return ctrlArmed;
}

function setPill(state, label, visible) {
  if (!statusPillEl || !statusLabelEl) return;
  statusPillEl.dataset.state = state;
  statusLabelEl.textContent = label;
  statusPillEl.classList.toggle("visible", Boolean(visible));
}

// ============================================================================
// xterm.js Initialization
// ============================================================================
const term = new Terminal({
  fontFamily: '"IBM Plex Mono", ui-monospace, "SF Mono", Menlo, monospace',
  fontSize: currentFontSize,
  fontWeight: "400",
  fontWeightBold: "600",
  lineHeight: 1.24,
  letterSpacing: 0,
  cursorBlink: true,
  cursorStyle: "block",
  cursorInactiveStyle: "outline",
  scrollback: 5000,
  convertEol: false,
  allowTransparency: false,
  allowProposedApi: false,
  macOptionIsMeta: true,
  macOptionClickForcesSelection: true,
  rightClickSelectsWord: true,
  theme: CAPYSTORE_THEME,
});

const fitAddon = new FitAddon();
term.loadAddon(fitAddon);
term.open(hostEl);

// Disable unwanted iOS autocorrect / autocapitalize / smart quotes on xterm's hidden textarea
function hardenTextarea(el) {
  if (!el) return;
  el.setAttribute("autocorrect", "off");
  el.setAttribute("autocapitalize", "off");
  el.setAttribute("autocomplete", "off");
  el.setAttribute("spellcheck", "false");
  el.setAttribute("data-gramm", "false");
  el.setAttribute("data-gramm_editor", "false");
  el.setAttribute("data-enable-grammarly", "false");
  el.setAttribute("inputmode", "text");
  el.setAttribute("enterkeyhint", "send");
  el.spellcheck = false;
}

hardenTextarea(term.textarea);
if (hostEl) {
  const taObserver = new MutationObserver(() => {
    hardenTextarea(term.textarea || hostEl.querySelector("textarea.xterm-helper-textarea"));
  });
  taObserver.observe(hostEl, { childList: true, subtree: true });
}

// Hardware keyboard support (macOS + iPadOS): Cmd+C copy, Cmd+V paste, Cmd+K clear, Cmd+/-/0 zoom, Ctrl+C pass-through
term.attachCustomKeyEventHandler((ev) => {
  if (ev.type !== "keydown") return true;

  // Always let Ctrl+C / Ctrl+D / Ctrl+Z reach the PTY directly
  if (ev.ctrlKey && !ev.metaKey) {
    return true;
  }

  if (ev.metaKey && !ev.ctrlKey && !ev.altKey) {
    const key = ev.key.toLowerCase();
    if (key === "c" && term.hasSelection()) {
      const sel = term.getSelection();
      if (sel && navigator.clipboard?.writeText) {
        navigator.clipboard.writeText(sel).catch(() => {});
      }
      return false;
    }
    if (key === "v") {
      // Allow browser/WebKit native paste event into xterm's textarea (avoids double-paste)
      return true;
    }
    if (key === "k") {
      term.clear();
      return false;
    }
    if (key === "=" || key === "+") {
      setFontSize(currentFontSize + 1);
      return false;
    }
    if (key === "-") {
      setFontSize(currentFontSize - 1);
      return false;
    }
    if (key === "0") {
      setFontSize(FONT_DEFAULT);
      return false;
    }
  }

  return true;
});

// ============================================================================
// WebSocket PTY Streaming (/pty/<sessionId>?t=<token>)
// ============================================================================
function sendBytes(bytes) {
  if (!socket || socket.readyState !== WebSocket.OPEN) return false;
  if (!bytes || bytes.byteLength === 0) return false;
  try {
    socket.send(bytes);
    return true;
  } catch {
    return false;
  }
}

function sendText(str) {
  if (typeof str !== "string" || str.length === 0) return false;
  return sendBytes(encoder.encode(str));
}

function sendControlFrame(obj) {
  if (!socket || socket.readyState !== WebSocket.OPEN) return false;
  try {
    socket.send(JSON.stringify(obj));
    return true;
  } catch {
    return false;
  }
}

function sendResize(force = false) {
  const cols = term.cols;
  const rows = term.rows;
  if (!cols || !rows) return;
  if (!force && cols === lastSentCols && rows === lastSentRows) return;
  if (sendControlFrame({ t: "resize", cols, rows })) {
    lastSentCols = cols;
    lastSentRows = rows;
  }
}

function fitNow(forceSend = false) {
  try {
    fitAddon.fit();
  } catch {
    return;
  }
  sendResize(forceSend);
}

function scheduleFit(forceSend = false) {
  if (resizeTimer !== null) clearTimeout(resizeTimer);
  resizeTimer = setTimeout(() => {
    resizeTimer = null;
    fitNow(forceSend);
  }, RESIZE_DEBOUNCE_MS);
}

// Forward interactive keystrokes from xterm as UTF-8 binary frames.
// When sticky ctrl is armed from Swift, intercept the next single printable ASCII keystroke
// (from either iOS software keyboard or hardware keyboard) and emit its control byte.
term.onData((data) => {
  if (ctrlArmed && typeof data === "string" && data.length === 1) {
    const ctrlByte = toControlByte(data);
    if (ctrlByte !== null) {
      sendBytes(new Uint8Array([ctrlByte]));
      consumeCtrl();
      return;
    }
    const code = data.charCodeAt(0);
    if (code >= 0x01 && code <= 0x1f) {
      sendText(data);
      consumeCtrl();
      return;
    }
  }
  sendText(data);
});

term.onBinary((data) => {
  const bytes = new Uint8Array(data.length);
  for (let i = 0; i < data.length; i++) {
    bytes[i] = data.charCodeAt(i) & 0xff;
  }
  sendBytes(bytes);
});

function clearReconnect() {
  if (reconnectTimer !== null) {
    clearTimeout(reconnectTimer);
    reconnectTimer = null;
  }
}

function closeCurrentSocket() {
  clearReconnect();
  socketSeq++;
  const ws = socket;
  socket = null;
  lastSentCols = 0;
  lastSentRows = 0;
  if (ws) {
    ws.onopen = null;
    ws.onmessage = null;
    ws.onclose = null;
    ws.onerror = null;
    try {
      ws.close(1000, "switch");
    } catch {}
  }
}

function handleTextMessage(text) {
  if (text.length >= 2 && text.charCodeAt(0) === 0x7b /* '{' */) {
    try {
      const msg = JSON.parse(text);
      if (msg && typeof msg === "object" && typeof msg.t === "string") {
        if (msg.t === "replay" && typeof msg.dataBase64 === "string") {
          const bytes = base64ToBytes(msg.dataBase64);
          if (bytes.byteLength > 0) term.write(bytes);
          return;
        }
        if (msg.t === "data" && typeof msg.dataBase64 === "string") {
          const bytes = base64ToBytes(msg.dataBase64);
          if (bytes.byteLength > 0) term.write(bytes);
          return;
        }
        if (msg.t === "exit") {
          sessionEnded = true;
          const code = msg.code ?? msg.exitCode ?? 0;
          term.write(`\r\n\x1b[90m[session exited: ${code}]\x1b[0m\r\n`);
          setPill("exited", `exited (${code})`, true);
          return;
        }
        if (msg.t === "error") {
          const errMsg = msg.message || "terminal error";
          term.write(`\r\n\x1b[31m[${errMsg}]\x1b[0m\r\n`);
          setPill("error", errMsg, true);
          return;
        }
        if (msg.t === "status" || msg.t === "pong") {
          return;
        }
      }
    } catch {
      // Not JSON — fall through and render raw text
    }
  }
  term.write(text);
}

function connectSession(sessionId, { isReconnect = false } = {}) {
  closeCurrentSocket();
  currentSessionId = String(sessionId || "default").trim() || "default";
  sessionEnded = false;
  if (!isReconnect) {
    reconnectDelayMs = 250;
    reconnectAttempts = 0;
  }

  if (!TOKEN) {
    setPill("error", "missing token", true);
    return;
  }

  const seq = ++socketSeq;
  const wsUrl = `${WS_ORIGIN}/pty/${encodeURIComponent(currentSessionId)}?t=${encodeURIComponent(TOKEN)}`;
  setPill("connecting", "connecting", true);

  let ws;
  try {
    ws = new WebSocket(wsUrl);
  } catch {
    setPill("error", "socket failed", true);
    scheduleReconnect(seq);
    return;
  }

  ws.binaryType = "arraybuffer";
  socket = ws;

  ws.onopen = () => {
    if (seq !== socketSeq) return;
    reconnectDelayMs = 250;
    reconnectAttempts = 0;
    setPill("connected", "connected", false);
    fitNow(true);
  };

  ws.onmessage = (ev) => {
    if (seq !== socketSeq) return;
    if (ev.data instanceof ArrayBuffer) {
      if (ev.data.byteLength > 0) {
        term.write(new Uint8Array(ev.data));
      }
    } else if (typeof ev.data === "string") {
      handleTextMessage(ev.data);
    } else if (ev.data instanceof Blob) {
      ev.data.arrayBuffer().then((ab) => {
        if (seq === socketSeq && ab.byteLength > 0) {
          term.write(new Uint8Array(ab));
        }
      }).catch(() => {});
    }
  };

  ws.onclose = (ev) => {
    if (seq !== socketSeq) return;
    socket = null;
    if (sessionEnded || ev.code === 1000 || disposed) {
      return;
    }
    if (reconnectAttempts >= MAX_RECONNECT_ATTEMPTS) {
      setPill("disconnected", "disconnected", true);
      return;
    }
    setPill("connecting", "reconnecting", true);
    scheduleReconnect(seq);
  };

  ws.onerror = () => {
    // onclose handles reconnect
  };
}

function scheduleReconnect(expectedSeq) {
  if (disposed || sessionEnded || reconnectTimer !== null) return;
  if (reconnectAttempts >= MAX_RECONNECT_ATTEMPTS) {
    setPill("disconnected", "disconnected", true);
    return;
  }
  reconnectAttempts += 1;
  const delay = reconnectDelayMs;
  reconnectDelayMs = Math.min(4000, Math.round(reconnectDelayMs * 1.7));
  reconnectTimer = setTimeout(() => {
    reconnectTimer = null;
    if (disposed || sessionEnded || expectedSeq !== socketSeq) return;
    connectSession(currentSessionId, { isReconnect: true });
  }, delay);
}

// ============================================================================
// Resize & Font Load Observers (50 ms debounce)
// ============================================================================
if (typeof ResizeObserver === "function" && hostEl) {
  const ro = new ResizeObserver(() => scheduleFit(false));
  ro.observe(hostEl);
}
window.addEventListener("resize", () => scheduleFit(false), { passive: true });
if (window.visualViewport) {
  window.visualViewport.addEventListener("resize", () => scheduleFit(false), { passive: true });
}
if (document.fonts && document.fonts.ready) {
  document.fonts.ready.then(() => {
    // Re-measure cell metrics once IBM Plex Mono finishes loading
    fitNow(true);
  }).catch(() => {});
}

// ============================================================================
// Global Swift Bridge API (window.cobaltTerm)
// ============================================================================
function setFontSize(px) {
  const clamped = clampFontSize(px);
  if (clamped !== currentFontSize) {
    currentFontSize = clamped;
    term.options.fontSize = clamped;
    fitNow(true);
  }
  return currentFontSize;
}

function sendControl(sig) {
  if (typeof sig !== "string" || !sig.length) return false;
  const key = sig.trim().toUpperCase();
  if (key in CONTROL_SEQUENCES) {
    return sendText(CONTROL_SEQUENCES[key]);
  }
  if (PROCESS_SIGNALS.has(key)) {
    return sendControlFrame({ t: "signal", signal: key });
  }
  // Support generic CTRL+<letter> (e.g. CTRL+G -> 0x07)
  const ctrlMatch = key.match(/^CTRL\+([A-Z])$/);
  if (ctrlMatch) {
    const code = ctrlMatch[1].charCodeAt(0) - 64;
    return sendBytes(new Uint8Array([code]));
  }
  return false;
}

function clear() {
  term.clear();
  return true;
}

function switchSession(sessionId) {
  const nextId = String(sessionId || "").trim();
  if (!nextId) return false;
  consumeCtrl();
  term.reset();
  connectSession(nextId);
  return true;
}

function getSelection() {
  return term.getSelection() || "";
}

window.cobaltTerm = {
  sendText,
  sendControl,
  setCtrlArmed,
  isCtrlArmed: () => ctrlArmed,
  get onCtrlConsumed() {
    return onCtrlConsumedCallback;
  },
  set onCtrlConsumed(fn) {
    onCtrlConsumedCallback = typeof fn === "function" ? fn : null;
  },
  setFontSize,
  clear,
  switchSession,
  getSelection,
  focus: () => term.focus(),
  blur: () => term.blur(),
  fit: () => fitNow(true),
  getState: () => ({
    sessionId: currentSessionId,
    connected: Boolean(socket && socket.readyState === WebSocket.OPEN),
    cols: term.cols,
    rows: term.rows,
    fontSize: currentFontSize,
    ctrlArmed,
  }),
};

window.addEventListener("pagehide", () => {
  disposed = true;
  closeCurrentSocket();
});

// Initial fit & connect
fitNow(false);
connectSession(currentSessionId);
