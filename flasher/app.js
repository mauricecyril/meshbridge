// MeshBridge web flasher: shows the boards from firmware.json, hands the
// chosen board's manifest to ESP Web Tools (ESP32), or links the .uf2 file
// (nRF52840), then reads the bridge's pairing passkey over Web Serial.
//
// firmware.json is made by tools/make-release.py and sits next to this page.
// Nothing from it is ever inserted as HTML: names go in with textContent,
// file names and pictures must match strict patterns.

const FILE_RE = /^[A-Za-z0-9._+-]{1,100}$/;
const PICTURES = new Set(["cube", "devkit", "xiao", "heltec", "core", "stick", "nrf"]);

const $ = (id) => document.getElementById(id);

function el(tag, attrs = {}, text) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) e.setAttribute(k, v);
  if (text !== undefined) e.textContent = text;
  return e;
}

function showError(message) {
  const p = $("load-error");
  p.textContent = message;
  p.hidden = false;
}

async function loadCatalog() {
  const resp = await fetch("firmware.json", { cache: "no-cache" });
  if (!resp.ok) throw new Error(`firmware.json: HTTP ${resp.status}`);
  const text = await resp.text();
  if (text.length > 256 * 1024) throw new Error("firmware.json is too large");
  const cat = JSON.parse(text);
  if (cat.schema !== 1 || !Array.isArray(cat.groups)) throw new Error("firmware.json has an unknown format");
  return cat;
}

function validBoard(b) {
  if (!b || typeof b.slug !== "string" || !/^[a-z0-9_-]{1,40}$/.test(b.slug)) return false;
  if (typeof b.name !== "string" || !b.name) return false;
  if (b.update === "esp") return typeof b.manifest === "string" && FILE_RE.test(b.manifest);
  if (b.update === "dfu") return b.uf2 && typeof b.uf2.file === "string" && FILE_RE.test(b.uf2.file);
  return false;
}

let chosen = null;

function choose(board, button) {
  chosen = board;
  for (const b of document.querySelectorAll(".board")) b.setAttribute("aria-pressed", "false");
  button.setAttribute("aria-pressed", "true");
  $("chosen-name").textContent = board.name;
  $("step2").hidden = false;
  const esp = board.update === "esp";
  $("step3-esp").hidden = !esp;
  $("step3-uf2").hidden = esp;
  $("step4").hidden = false;
  $("boot-hint").textContent = board.boot ? `If it does not start: ${board.boot}` : "";
  $("pair-hint").textContent = board.pair ? `Later, to pair another phone: ${board.pair}` : "";
  if (esp) {
    $("install").setAttribute("manifest", board.manifest);
  } else {
    const link = $("uf2-link");
    link.href = board.uf2.file;
    link.setAttribute("download", board.uf2.file);
    $("uf2-size").textContent = `(${board.uf2.file}, ${Math.round(board.uf2.size / 1024)} KB)`;
  }
  $("step2").scrollIntoView({ behavior: "smooth", block: "start" });
}

function render(cat) {
  if (typeof cat.version === "string" && /^[A-Za-z0-9.+_-]{1,31}$/.test(cat.version)) {
    $("version").textContent = `Firmware version ${cat.version}.`;
  }
  const root = $("boards");
  root.replaceChildren();
  for (const g of cat.groups.slice(0, 20)) {
    if (!g || !Array.isArray(g.boards)) continue;
    const boards = g.boards.slice(0, 50).filter(validBoard);
    if (!boards.length) continue;
    root.append(el("h3", {}, String(g.title || "")));
    const grid = el("div", { class: "grid" });
    for (const b of boards) {
      const button = el("button", { class: "board", type: "button", "aria-pressed": "false" });
      const pic = PICTURES.has(b.picture) ? b.picture : "devkit";
      button.append(el("img", { src: `img/${pic}.svg`, alt: "", width: "56", height: "56" }), el("span", {}, b.name));
      button.addEventListener("click", () => choose(b, button));
      grid.append(button);
    }
    root.append(grid);
  }
  if (!root.children.length) showError("No boards found in firmware.json.");
}

// --- Passkey over Web Serial -------------------------------------------------
// The bridge prints "Control passkey for the phone app: 123456" at start-up
// and answers the console command "passkey" with "passkey 123456". Both only
// ever go over the USB cable.
const PASSKEY_RE = /passkey(?: for the phone app:)? (\d{6})/;

async function readPasskey() {
  const status = $("passkey-status");
  const out = $("passkey");
  const button = $("passkey-button");
  if (!("serial" in navigator)) {
    status.textContent = "This browser cannot open serial ports: use Chrome or Edge.";
    return;
  }
  let port;
  try {
    port = await navigator.serial.requestPort();
  } catch {
    status.textContent = "No port chosen. Click again and pick the board.";
    return;
  }
  button.disabled = true;
  status.textContent = "Asking the bridge…";
  let reader;
  try {
    await port.open({ baudRate: 115200 });
    // Lines released: on boards with an auto-reset circuit the chip keeps running.
    await port.setSignals({ dataTerminalReady: false, requestToSend: false });
    const writer = port.writable.getWriter();
    reader = port.readable.getReader();
    const decoder = new TextDecoder();
    let text = "";
    const deadline = Date.now() + 10000;
    let lastAsk = 0;
    let pending = null; // one read at a time, kept across timeouts so no data is lost
    while (Date.now() < deadline) {
      if (Date.now() - lastAsk > 2000) {
        await writer.write(new TextEncoder().encode("passkey\r\n"));
        lastAsk = Date.now();
      }
      pending = pending || reader.read();
      const timeout = new Promise((r) => setTimeout(() => r({ timeout: true }), 500));
      const res = await Promise.race([pending, timeout]);
      if (res.timeout) continue;
      pending = null;
      if (res.done) break;
      text = (text + decoder.decode(res.value, { stream: true })).slice(-4096);
      const m = PASSKEY_RE.exec(text);
      if (m) {
        out.textContent = m[1];
        out.hidden = false;
        status.textContent = "Write it down. You type it once, when the app pairs with the bridge.";
        writer.releaseLock();
        return;
      }
    }
    writer.releaseLock();
    status.textContent = "The bridge did not answer. Press its reset button once, wait 5 seconds, and try again.";
  } catch (e) {
    status.textContent = `Could not read from the board (${e.message || e}). Unplug it, plug it in again and retry.`;
  } finally {
    try {
      if (reader) {
        await reader.cancel();
        reader.releaseLock();
      }
    } catch { /* already closed */ }
    try { await port.close(); } catch { /* already closed */ }
    button.disabled = false;
  }
}

// --- Start -------------------------------------------------------------------
if (!("serial" in navigator)) $("browser-warning").hidden = false;
$("passkey-button").addEventListener("click", readPasskey);
loadCatalog().then(render).catch((e) => {
  $("boards").replaceChildren();
  showError(`Could not load the list of boards (${e.message}). Reload the page; if it keeps failing, download the files from the project's GitHub release instead.`);
});
