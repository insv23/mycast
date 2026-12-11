import { Service, type Action, type AppInfo, type Row, type View } from "./mygo";

// ---- state ----------------------------------------------------------------

let view: View | null = null;
let sel = "";                 // chosen layer
let selKey: string | null = null;
let draft = { kind: "default" as "default" | "app" | "key" | "block" };
let appQuery = "";
let noteValue = "";
let savedNote = "";
let addOpen = false;
let addStep: "kind" | "mods" = "kind";
let pending = new Set<string>();
let keyMods = new Set<string>();
let keyTarget: string | null = null;
let composing = false;
let noteDirty = false;

const icons = new Map<string, string>();
const names = new Map<string, string>();

// ---- keyboard -------------------------------------------------------------

type K = { id: string; label: string; w: number; gap?: boolean };

const row = (spec: [string, string, number][]): K[] =>
  spec.map(([id, label, w]) => ({ id, label, w }));

/** 修饰键不在键盘图上绑定，但占回原来那格，让其余键留在物理位置。 */
const gap = (w: number): K => ({ id: "", label: "", w, gap: true });

const ROWS: K[][] = [
  row([
    ["escape", "esc", 1],
    ...Array.from({ length: 12 }, (_, i) => [`f${i + 1}`, `F${i + 1}`, 1.125] as [string, string, number]),
  ]),
  row([
    ["grave", "`", 1], ["1", "1", 1], ["2", "2", 1], ["3", "3", 1], ["4", "4", 1], ["5", "5", 1],
    ["6", "6", 1], ["7", "7", 1], ["8", "8", 1], ["9", "9", 1], ["0", "0", 1], ["minus", "-", 1],
    ["equal", "=", 1], ["delete", "delete", 2],
  ]),
  row([
    ["tab", "tab", 1.5], ["q", "Q", 1], ["w", "W", 1], ["e", "E", 1], ["r", "R", 1], ["t", "T", 1],
    ["y", "Y", 1], ["u", "U", 1], ["i", "I", 1], ["o", "O", 1], ["p", "P", 1],
    ["leftbracket", "[", 1], ["rightbracket", "]", 1], ["backslash", "\\", 1.5],
  ]),
  [
    gap(1.75),
    ...row([
      ["a", "A", 1], ["s", "S", 1], ["d", "D", 1], ["f", "F", 1], ["g", "G", 1],
      ["h", "H", 1], ["j", "J", 1], ["k", "K", 1], ["l", "L", 1], ["semicolon", ";", 1],
      ["quote", "'", 1], ["return", "return", 2.25],
    ]),
  ],
  [
    gap(2.25),
    ...row([
      ["z", "Z", 1], ["x", "X", 1], ["c", "C", 1], ["v", "V", 1], ["b", "B", 1],
      ["n", "N", 1], ["m", "M", 1], ["comma", ",", 1], ["period", ".", 1], ["slash", "/", 1],
    ]),
    gap(1.75),
    ...row([["up", "↑", 1]]),
  ],
  row([
    ["space", "space", 6.25],
    ["left", "←", 1], ["down", "↓", 1], ["right", "→", 1],
  ]),
];

const GLYPH: Record<string, [string, string]> = {
  lcmd: ["cmd", "L"], rcmd: ["cmd", "R"], lalt: ["alt", "L"], ralt: ["alt", "R"],
  lctrl: ["ctrl", "L"], rctrl: ["ctrl", "R"], lshift: ["shift", "L"], rshift: ["shift", "R"],
  caps: ["", ""],
  fn: ["", ""],
};

/** 修饰键在侧栏和选择弹窗里用同一份 SVG 字形。 */
function modCap(m: string): string {
  const [g, side] = GLYPH[m] ?? ["", ""];
  if (!g) return `<span class="cap2 txt">${esc(m)}</span>`;
  return `<span class="cap2${side ? " side" : ""}"><svg><use href="#g-${g}"/></svg>${side ? `<i>${side}</i>` : ""}</span>`;
}

/** 一层在侧栏里就是它要按的那几个键，没有别的装饰。 */
function capsOf(r: Row): string {
  return r.mods.map(modCap).join("");
}

const MODS = ["lctrl", "lalt", "lshift", "lcmd", "rctrl", "ralt", "rshift", "rcmd"];

const KEY_SYM: Record<string, string> = {
  lctrl: "⌃", rctrl: "⌃", lalt: "⌥", ralt: "⌥",
  lshift: "⇧", rshift: "⇧", lcmd: "⌘", rcmd: "⌘",
};

type ExtraKeySpec = {
  id: string;
  label: string;
  icon?: string;
  tip?: string;
};

type ExtraKeyGroup = {
  title: string;
  rows: ExtraKeySpec[][];
};

const EXTRA_KEY_GROUPS: ExtraKeyGroup[] = [
  {
    title: "扩展功能键（F20 预留给 Caps Lock 层）",
    rows: [
      [
        { id: "f13", label: "F13" }, { id: "f14", label: "F14" }, { id: "f15", label: "F15" },
        { id: "f16", label: "F16" }, { id: "f17", label: "F17" }, { id: "f18", label: "F18" },
        { id: "f19", label: "F19" },
      ],
    ],
  },
  {
    title: "导航与编辑",
    rows: [
      [
        { id: "forwarddelete", label: "⌦ Del", tip: "向后删除 (Forward Delete)" },
        { id: "home", label: "Home" },
        { id: "end", label: "End" },
        { id: "pageup", label: "PgUp" },
        { id: "pagedown", label: "PgDn" },
        { id: "help", label: "Help" },
      ],
    ],
  },
  {
    title: "多媒体与系统",
    rows: [
      [
        { id: "playpause", label: "播放", icon: "g-play", tip: "播放 / 暂停" },
        { id: "prevtrack", label: "上一曲", icon: "g-prev" },
        { id: "nexttrack", label: "下一曲", icon: "g-next" },
        { id: "mute", label: "静音", icon: "g-mute" },
      ],
      [
        { id: "volumedown", label: "音量-", icon: "g-vol-down" },
        { id: "volumeup", label: "音量+", icon: "g-vol-up" },
        { id: "brightnessdown", label: "亮度-", icon: "g-bright-down" },
        { id: "brightnessup", label: "亮度+", icon: "g-bright-up" },
      ],
    ],
  },
  {
    title: "小键盘",
    rows: [
      [
        { id: "kp0", label: "KP0" }, { id: "kp1", label: "KP1" }, { id: "kp2", label: "KP2" },
        { id: "kp3", label: "KP3" }, { id: "kp4", label: "KP4" }, { id: "kp5", label: "KP5" },
        { id: "kp6", label: "KP6" }, { id: "kp7", label: "KP7" }, { id: "kp8", label: "KP8" },
        { id: "kp9", label: "KP9" },
      ],
      [
        { id: "kpdecimal", label: "KP." }, { id: "kpplus", label: "KP+" }, { id: "kpminus", label: "KP-" },
        { id: "kpmultiply", label: "KP*" }, { id: "kpdivide", label: "KP/" }, { id: "kpequals", label: "KP=" },
        { id: "kpenter", label: "KP↵", tip: "小键盘回车" }, { id: "kpclear", label: "Clear" },
      ],
    ],
  },
];

const KEY_ICON: Record<string, string> = {
  playpause: "g-play",
  prevtrack: "g-prev",
  nexttrack: "g-next",
  mute: "g-mute",
  volumedown: "g-vol-down",
  volumeup: "g-vol-up",
  brightnessdown: "g-bright-down",
  brightnessup: "g-bright-up",
};

const KEY_SHORT_LABEL: Record<string, string> = {
  grave: "`",
  minus: "-",
  equal: "=",
  leftbracket: "[",
  rightbracket: "]",
  backslash: "\\",
  semicolon: ";",
  quote: "'",
  comma: ",",
  period: ".",
  slash: "/",
  escape: "Esc",
  return: "↵",
  delete: "⌫",
  tab: "Tab",
  space: "Space",
  left: "←",
  right: "→",
  up: "↑",
  down: "↓",
  forwarddelete: "⌦",
  home: "Home",
  end: "End",
  pageup: "PgUp",
  pagedown: "PgDn",
  help: "Help",
  playpause: "播放",
  prevtrack: "上一曲",
  nexttrack: "下一曲",
  mute: "静音",
  volumedown: "音量-",
  volumeup: "音量+",
  brightnessdown: "亮度-",
  brightnessup: "亮度+",
  kpdecimal: "KP.",
  kpplus: "KP+",
  kpminus: "KP-",
  kpmultiply: "KP*",
  kpdivide: "KP/",
  kpequals: "KP=",
  kpenter: "KP↵",
  kpclear: "CLR",
};

const KEY_FULL_LABEL: Record<string, string> = {
  grave: "`",
  minus: "-",
  equal: "=",
  leftbracket: "[",
  rightbracket: "]",
  backslash: "\\",
  semicolon: ";",
  quote: "'",
  comma: ",",
  period: ".",
  slash: "/",
  escape: "Esc",
  return: "Return",
  delete: "Delete",
  tab: "Tab",
  space: "Space",
  left: "←",
  right: "→",
  up: "↑",
  down: "↓",
  forwarddelete: "Forward Delete (⌦)",
  home: "Home",
  end: "End",
  pageup: "Page Up",
  pagedown: "Page Down",
  help: "Help",
  playpause: "播放 / 暂停",
  prevtrack: "上一曲",
  nexttrack: "下一曲",
  mute: "静音",
  volumedown: "音量 -",
  volumeup: "音量 +",
  brightnessdown: "亮度 -",
  brightnessup: "亮度 +",
  kpdecimal: "KP .",
  kpplus: "KP +",
  kpminus: "KP -",
  kpmultiply: "KP *",
  kpdivide: "KP /",
  kpequals: "KP =",
  kpenter: "KP Enter",
  kpclear: "KP Clear",
};

const keyGlyph = (m: string) => KEY_SYM[m] ?? m;
const keySide = (m: string) => (m.startsWith("r") ? "R" : "L");
function shortKeyLabel(act: Action): string {
  const k = act.key ?? "";
  const keyText = KEY_SHORT_LABEL[k] ?? k.toUpperCase();
  return [...(act.mods ?? []).map((m) => keyGlyph(m) + keySide(m)), keyText].join("");
}
function fullKeyLabel(act: Action): string {
  const k = act.key ?? "";
  const keyText = KEY_FULL_LABEL[k] ?? k.toUpperCase();
  return [...(act.mods ?? []).map((m) => keyGlyph(m) + keySide(m)), keyText].join(" ");
}
function resetKeyDraft(act?: Action) {
  keyMods = new Set(act?.type === "key" ? act.mods ?? [] : []);
  keyTarget = act?.type === "key" ? act.key ?? null : null;
}
function keyValue(): string | null {
  if (!keyTarget) return null;
  const mods = [...keyMods].sort().join("+");
  return mods ? `${mods}:${keyTarget}` : keyTarget;
}
const esc = (s: string) =>
  s.replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]!);

// ---- data helpers ---------------------------------------------------------

function layer(): Row | undefined {
  return view?.rows.find((r) => r.id === sel);
}

function bindingFor(id: string): Action | null | undefined {
  const r = layer();
  if (!r) return undefined;
  return id === "@single" ? r.onRelease : id === "@double" ? r.onDoubleTap : r.keys?.[id];
}

/** The name an app is shown by, from the list Go read. */
function appName(bundleID: string): string {
  return names.get(bundleID) ?? bundleID;
}

/**
 * 同一个软件重装后图标会变：列表换新时把页面画着的图标重问一遍，
 * 变了才重画。旧图留到新图到了再换，中间不闪。
 */
function revalidateIcons() {
  for (const id of [...icons.keys()]) {
    void Service.icon(id)
      .then((url) => {
        if (icons.get(id) === url) return;
        icons.set(id, url);
        render();
      })
      .catch(() => {});
  }
}

function iconFor(bundleID: string): string {
  const hit = icons.get(bundleID);
  if (hit !== undefined) return hit;
  icons.set(bundleID, "");
  Service.icon(bundleID).then((url) => {
    icons.set(bundleID, url);
    if (url) render();
  });
  return "";
}

/** What a key shows under its letter. Any remark takes display priority. */
function keyFace(act: Action | null | undefined): { cls: string; html: string; tip?: string } {
  if (!act) return { cls: "", html: "" };
  const note = (act.text ?? "").trim();
  if (act.type === "block") {
    return {
      cls: "on blocked",
      html: `<svg class="ban"><use href="#g-ban"/></svg><span class="tx">${esc(note || "屏蔽")}</span>`,
      tip: note ? `屏蔽 · ${note}` : "屏蔽",
    };
  }
  if (act.type === "note") {
    return { cls: "on", html: `<span class="tx">${esc(note)}</span>`, tip: note };
  }
  if (act.type === "app") {
    const id = act.bundleID ?? "";
    const name = appName(id);
    if (note) {
      return { cls: "on", html: `<span class="tx">${esc(note)}</span>`, tip: `${name} · ${note}` };
    }
    const url = iconFor(id);
    return { cls: "on", html: url ? `<span class="ic"><img src="${url}" alt=""></span>` : "", tip: name };
  }
  const full = fullKeyLabel(act);
  if (note) {
    return { cls: "on", html: `<span class="tx">${esc(note)}</span>`, tip: `${full} · ${note}` };
  }
  const icon = act.key && !(act.mods?.length) ? KEY_ICON[act.key] : undefined;
  if (icon) {
    return { cls: "on", html: `<svg class="kic"><use href="#${icon}"/></svg>`, tip: full };
  }
  return { cls: "on", html: `<span class="tx">${esc(shortKeyLabel(act))}</span>`, tip: full };
}

// ---- render ---------------------------------------------------------------

const rail = document.getElementById("rail")!;
const board = document.getElementById("board")!;
const insp = document.getElementById("insp")!;

function render() {
  hideTip();
  renderRail();
  renderBoard();
  renderInsp();
}

function renderRail() {
  const rows = view?.rows ?? [];
  const groups: { title: string; id?: string; items: Row[] }[] = [{ title: "", items: [] }];
  for (const r of rows) {
    if (r.kind === "divider") groups.push({ title: r.label, id: r.id, items: [] });
    else groups[groups.length - 1]!.items.push(r);
  }

  let html = `<div class="rows" style="padding-top:8px">`;
  for (const g of groups) {
    if (g.title !== undefined && g !== groups[0]) {
      html += `<div class="sect" data-drag="${esc(g.id ?? "")}"><span class="ln"></span></div>`;
    }
    for (const r of g.items) {
      const n = Object.keys(r.keys ?? {}).length + (r.onRelease ? 1 : 0) + (r.onDoubleTap ? 1 : 0);
      html += `<div class="lrow${r.id === sel ? " on" : ""}" data-id="${esc(r.id)}" data-tip="${esc(r.title)}">
        <span class="caps">${capsOf(r)}</span>
        ${n ? `<span class="n">${n}</span>` : ""}
      </div>`;
    }
  }
  html += `</div>`;

  html += `<div class="add" data-act="open-add" data-tip="新建"><svg><use href="#g-plus"/></svg></div>`;
  rail.innerHTML = html;
  renderSheet();
}

const sheetHost = document.createElement("div");
document.body.appendChild(sheetHost);

function renderSheet() {
  if (!addOpen) {
    sheetHost.innerHTML = "";
    return;
  }
  if (addStep === "kind") {
    sheetHost.innerHTML = `<div class="overlay">
      <div class="sheet">
        <h3>新建</h3>
        <div class="opt" data-act="pick-hold">
          <svg><use href="#g-ctrl"/></svg>
          <span class="t"><b>快捷键层</b><span>按住修饰键触发一组按键</span></span>
          <span class="chev">›</span>
        </div>
        <div class="opt" data-act="add-divider">
          <svg><use href="#g-dash"/></svg>
          <span class="t"><b>分节线</b><span>在左侧列表分组，可拖动排序</span></span>
        </div>
        <div class="foot"><button class="btn" data-act="cancel-add">取消</button></div>
      </div>
    </div>`;
    return;
  }

  const chip = (id: string) =>
    `<button data-mod="${id}" class="${pending.has(id) ? "on" : ""}">${modCap(id)}</button>`;
  const hasCaps = pending.has("caps");
  sheetHost.innerHTML = `<div class="overlay">
    <div class="sheet">
      <h3>选择修饰键</h3>
      <div class="hint">可单选，也可多选组合</div>
      <div class="mrow"><span class="side">左</span><span class="mset">${MODS.slice(0, 4).map(chip).join("")}</span></div>
      <div class="mrow"><span class="side">右</span><span class="mset">${MODS.slice(4).map(chip).join("")}</span></div>
      <div class="mrow"><span class="side">其他</span><span class="mset">${chip("caps")}</span></div>
      ${hasCaps ? `<div class="caps-warn">
        <div class="cw-head"><svg><use href="#g-warn"/></svg><b>使用 Caps Lock 作为层键</b></div>
        <ul>
          <li>为实现免驱动监听，MyCast 会在该层有实际绑定时，将物理 Caps Lock 临时映射为 <code>F20</code>；</li>
          <li>生效期间，系统原生的<b>大写锁定</b>和<b>「使用大写锁定键切换 ABC 输入法」</b>会失效（删除所有 Caps Lock 层或退出 MyCast 后自动恢复）；</li>
          <li>如需切换输入法，推荐在 MyCast 中将<b>左 Command 单击</b>映射为 <code>F19</code>，再在系统设置里将「选择上一个输入法」设为 <code>F19</code>，即可轻按左 Command 切换输入法。</li>
        </ul>
      </div>` : ""}
      <div class="foot">
        <button class="btn" data-act="cancel-add">${hasCaps ? "放弃创建" : "取消"}</button>
        <button class="btn pri" data-act="create-layer" ${pending.size ? "" : "disabled"}>${hasCaps ? "继续创建" : "创建"}</button>
      </div>
    </div>
  </div>`;
}

function renderBoard() {
  const r = layer();
  if (!r) {
    board.innerHTML = `<div class="win-wrap"><span class="empty">还没有层</span></div>`;
    return;
  }

  const win = r.window || 350;
  const totalBindings = Object.keys(r.keys ?? {}).length + (r.onRelease ? 1 : 0) + (r.onDoubleTap ? 1 : 0);
  const subtitle = totalBindings ? `已绑定 ${totalBindings} 项` : `暂无绑定`;

  const pct = ((win - 10) / 790) * 100;
  let html = `<div class="head"><b>${esc(r.title)}</b><span>${subtitle}</span></div>`;

  const layerMods = new Set(r.mods ?? []);
  html += `<div class="win-wrap"><div class="kb">`;
  ROWS.forEach((keys, i) => {
    const cls = i === 0 ? "krow0" : i === ROWS.length - 1 ? "krow end" : "krow";
    html += `<div class="${cls}">`;
    for (const k of keys) {
      if (k.gap) {
        html += `<div class="kgap" style="width:calc(var(--u) * ${k.w})"></div>`;
        continue;
      }
      const w = i === 0 ? "" : ` style="width:calc(var(--u) * ${k.w})"`;
      if (layerMods.has(k.id)) {
        html += `<div class="k held-mod"${w} data-tip="当前层修饰键，单击和双击请在下方设置">
          <span class="kn">${esc(k.label)}</span></div>`;
        continue;
      }
      const face = keyFace(r.keys?.[k.id]);
      const selCls = selKey === k.id ? " sel" : "";
      const tip = face.tip ? ` data-tip="${esc(face.tip)}"` : "";
      html += `<div class="k ${face.cls}${selCls}" data-key="${k.id}"${w}${tip}>
        <span class="kn">${esc(k.label)}</span>${face.html}</div>`;
    }
    html += `</div>`;
  });
  html += `</div>`;
  html += `<div class="gesture">${gestureCap(r, "single")}${gestureCap(r, "double")}</div>`;
  html += `<div class="slider-row">
    <span class="lab">双击间隔</span>
    <div class="slider">
      <div class="track"></div>
      <div class="fill" id="twf" style="width:${pct}%"></div>
      <input type="range" id="tw" min="10" max="800" step="10" value="${win}">
    </div>
    <span class="v" id="twv" data-tip="双击恢复默认 350 ms">${win} ms</span>
    <button class="reset-btn${win !== 350 ? " show" : ""}" id="twr" data-tip="恢复默认 350 ms"><svg><use href="#g-reset"/></svg></button>
  </div></div>`;

  board.innerHTML = html;

  const tw = document.getElementById("tw") as HTMLInputElement | null;
  const twv = document.getElementById("twv");
  const twf = document.getElementById("twf");
  const twr = document.getElementById("twr");
  const applyWindowUI = (ms: number) => {
    if (tw) tw.value = String(ms);
    if (twv) twv.textContent = `${ms} ms`;
    if (twf) twf.style.width = `${((ms - 10) / 790) * 100}%`;
    if (twr) twr.classList.toggle("show", ms !== 350);
  };
  const saveWindow = (ms: number) => {
    applyWindowUI(ms);
    r.window = ms;
    void Service.setGestureWindow(r.id, ms);
  };
  if (tw) {
    tw.addEventListener("input", () => applyWindowUI(Number(tw.value)));
    // 松手时写盘，并同步页面内存里的这一层：否则下次重绘会拿旧值，
    // 把未设置过窗口的层又显示成默认 350。
    tw.addEventListener("change", () => saveWindow(Number(tw.value)));
  }
  twr?.addEventListener("click", () => {
    hideTip();
    saveWindow(350);
  });
  twv?.addEventListener("dblclick", () => {
    if ((r.window || 350) !== 350) saveWindow(350);
  });
}

function soloTriggerLabel(r: Row, kind: "single" | "double", bold = false): string {
  const name = bold ? `<b>${esc(r.title)}</b>` : r.title;
  const multi = (r.mods?.length ?? 0) > 1;
  if (kind === "single") {
    return multi ? `同时轻按 ${name}` : `轻按 ${name} 松开`;
  }
  return multi ? `同时连按两下 ${name}` : `连按两下 ${name}`;
}

/** 单击 / 双击键帽：帽面是它绑的东西，空着就是没绑。 */
function gestureCap(r: Row, kind: "single" | "double"): string {
  const binding = kind === "single" ? r.onRelease : r.onDoubleTap;
  const face = binding ? keyFace(binding) : { cls: "", html: "" };
  const sel = selKey === `@${kind}` ? " sel" : "";
  const baseHint = soloTriggerLabel(r, kind);
  const tip = face.tip ? `${baseHint} · ${face.tip}` : baseHint;
  return `<div class="g" data-key="@${kind}" data-tip="${esc(tip)}">
    <div class="k ${face.cls}${sel}">${face.html}</div>
    <span>${kind === "single" ? "单击" : "双击"}</span>
  </div>`;
}

function activeEditor(): HTMLElement | null {
  return document.getElementById(draft.kind === "app" ? "q" : "note-field");
}

function renderInsp() {
  // 拼音组合期间换掉输入框会破坏输入法；组合结束后再恢复重绘。
  if (composing) return;
  const prev = document.activeElement;
  const prevID = prev instanceof HTMLElement ? prev.id : "";
  const caret = prev instanceof HTMLInputElement || prev instanceof HTMLTextAreaElement ? prev.selectionStart : null;
  const r = layer();
  if (!r || !selKey) {
    const base = r ? esc(r.title) : "当前层的修饰键";
    const multi = (r?.mods?.length ?? 0) > 1;
    const soloLine = multi
      ? `或同时轻按 / 连按两下 <b>${base}</b>（下方「单击 / 双击」）`
      : `或直接轻按 / 连按 <b>${base}</b>（下方「单击 / 双击」）`;
    insp.innerHTML = `<div class="guide">
      <div class="guide-block">
        <div class="lab">开始配置</div>
        <div class="empty">左侧选层，中间点键，右侧改完即生效。</div>
      </div>
      <div class="guide-block">
        <div class="lab">触发方式</div>
        <div class="guide-list">
          <div class="empty">按住 <b>${base}</b> 再按键盘上的键</div>
          <div class="empty">${soloLine}</div>
        </div>
      </div>
      <div class="guide-block">
        <div class="lab">可设行为</div>
        <div class="empty">打开软件、发送按键、屏蔽，或保持默认并写备注标记外部快捷键。</div>
      </div>
    </div>`;
    return;
  }

  const gesture = selKey === "@single" || selKey === "@double";
  const act = bindingFor(selKey);
  const label = gesture ? (selKey === "@single" ? "单击" : "双击") : (KEY_SHORT_LABEL[selKey] ?? selKey.toUpperCase());
  const trigger = gesture
    ? soloTriggerLabel(r, selKey === "@single" ? "single" : "double", true)
    : `按住 <b>${esc(r.title)}</b> 再按 <b>${esc(label)}</b>`;

  let html = `<div class="insp-head">
    <span class="trigger">${trigger}</span>
  </div>`;

  html += `<div class="lab">当前行为</div>`;
  html += `<div class="effect">`;
  if (!act) {
    html += `<span class="name muted">无</span>`;
  } else if (act.type === "note") {
    html += `<span class="chip">默认</span><span class="name muted">保持系统或其他软件原行为</span>`;
  } else if (act.type === "app") {
    html += `<span class="chip">打开软件</span><img src="${iconFor(act.bundleID ?? "")}" alt=""><span class="name">${esc(appName(act.bundleID ?? ""))}</span>`;
  } else if (act.type === "key") {
    html += `<span class="chip">发送按键</span><span class="name">${esc(fullKeyLabel(act))}</span>`;
  } else {
    html += `<span class="chip block">屏蔽</span><span class="name muted">拦截此按键</span>`;
  }
  html += `<span class="done${Date.now() < flashUntil ? " show" : ""}">已保存</span></div>`;

  html += `<div class="note-row">
    <input class="field" id="note-field" placeholder="添加备注（优先显示在键帽上）" value="${esc(noteValue)}">
    <button class="btn pri note-save" data-act="save-note" ${noteDirty && !composing ? "" : "disabled"}>保存</button>
  </div>`;

  html += `<div class="lab">替换为</div>
    <div class="seg" id="seg">
      <button data-kind="default" class="${draft.kind === "default" ? "on" : ""}">默认</button>
      <button data-kind="app" class="${draft.kind === "app" ? "on" : ""}">软件</button>
      <button data-kind="key" class="${draft.kind === "key" ? "on" : ""}">按键</button>
      <button data-kind="block" class="${draft.kind === "block" ? "on" : ""}">屏蔽</button>
    </div>`;

  if (draft.kind === "default") {
    const hasCustomAction = Boolean(act && act.type !== "note");
    html += `<div class="block-card">
      <div class="block-desc">不接管此按键，保留系统或其他软件原本的快捷键。</div>
      ${hasCustomAction ? `<div class="block-act"><button class="btn" data-act="reset-action">恢复默认</button></div>` : ""}
    </div>`;
  } else if (draft.kind === "app") {
    html += `<div class="search"><input id="q" placeholder="搜索应用" value="${esc(appQuery)}"></div>
      <div class="results" id="results"></div>`;
  } else if (draft.kind === "key") {
    const chip = (id: string) => `<button data-keymod="${id}" class="${keyMods.has(id) ? "on" : ""}">${modCap(id)}</button>`;
    html += `<div class="lab">修饰键</div>
      <div class="mrow"><span class="side">左</span><span class="mset">${MODS.slice(0, 4).map(chip).join("")}</span></div>
      <div class="mrow"><span class="side">右</span><span class="mset">${MODS.slice(4).map(chip).join("")}</span></div>
      <div class="lab">目标按键</div>
      <div class="kp-scroll">
        <div class="kp">${ROWS.map((r, i) => {
          const cls = i === 0 ? "kpr0" : i === ROWS.length - 1 ? "kpr end" : "kpr";
          return `<div class="${cls}">${r.map((k) => {
            if (k.gap) return `<div class="kpg" style="width:calc(var(--kpu) * ${k.w})"></div>`;
            const w = i === 0 ? "" : ` style="width:calc(var(--kpu) * ${k.w})"`;
            return `<button data-target-key="${k.id}" class="${k.id === keyTarget ? "on" : ""}"${w}>${esc(/^[a-z]$/.test(k.id) ? k.id : k.label)}</button>`;
          }).join("")}</div>`;
        }).join("")}</div>
        ${EXTRA_KEY_GROUPS.map((g) => `<div class="kp-extra-group">
          <div class="kp-extra-title">${esc(g.title)}</div>
          ${g.rows.map((row) => `<div class="kp-extra-row">${row.map((item) => {
            const ic = item.icon ? `<svg><use href="#${item.icon}"/></svg>` : "";
            return `<button data-target-key="${item.id}" class="${item.id === keyTarget ? "on" : ""}"${item.tip ? ` data-tip="${esc(item.tip)}"` : ""}>${ic}<span>${esc(item.label)}</span></button>`;
          }).join("")}</div>`).join("")}
        </div>`).join("")}
      </div>`;
  } else if (draft.kind === "block") {
    const isBlocked = act?.type === "block";
    html += `<div class="block-card">
      <div class="block-desc">屏蔽后，按下此按键不会传给前台软件。</div>
      <div class="block-act">
        ${isBlocked
          ? `<button class="btn" data-act="unblock-key">取消屏蔽</button>`
          : `<button class="btn pri" data-act="block-key">屏蔽此按键</button>`}
      </div>
    </div>`;
  }

  html += `<div class="acts">${act ? `<button class="btn dgr" data-act="delete">清空此键</button>` : ""}</div>`;

  insp.innerHTML = html;

  const q = document.getElementById("q") as HTMLInputElement | null;
  if (q) {
    // 打字只重画列表，不动输入框本身，焦点和光标都不会丢。
    q.addEventListener("input", () => {
      appQuery = q.value;
      pickAt = -1;
      paintResults();
    });
    q.addEventListener("keydown", (e) => {
      if (e.key !== "ArrowDown" && e.key !== "ArrowUp" && e.key !== "Enter") return;
      const list = filteredApps();
      if (!list.length) return;
      if (e.key === "Enter") {
        const app = pickAt >= 0 ? list[pickAt] : list[0];
        if (!app) return;
        e.preventDefault();
        chooseApp(app);
        return;
      }
      e.preventDefault();
      const step = e.key === "ArrowDown" ? 1 : -1;
      pickAt = pickAt < 0 ? (step > 0 ? 0 : list.length - 1) : (pickAt + step + list.length) % list.length;
      paintResults();
      document.querySelector(".results .r.on")?.scrollIntoView({ block: "nearest" });
    });
    if (prevID === "q" || prevID !== "note-field") {
      focusEditor(q, prevID === "q" ? caret : null);
    }
    paintResults();
    void loadApps();
  }
  const noteField = document.getElementById("note-field") as HTMLInputElement | null;
  if (noteField) {
    noteField.addEventListener("compositionstart", () => { composing = true; });
    noteField.addEventListener("compositionend", () => {
      composing = false;
      syncNoteButton();
    });
    noteField.addEventListener("input", () => {
      noteValue = noteField.value;
      noteDirty = noteValue.trim() !== savedNote;
      syncNoteButton();
    });
    noteField.addEventListener("keydown", (e) => {
      if (e.key === "Enter" && !composing && noteDirty) {
        e.preventDefault();
        void saveCurrentNote();
      }
    });
    if (prevID === "note-field") {
      focusEditor(noteField, caret);
    }
  }
}

function syncNoteButton() {
  const btn = document.querySelector<HTMLButtonElement>("[data-act='save-note']");
  if (btn) btn.disabled = !noteDirty || composing;
}

async function saveCurrentNote() {
  if (!selKey) return;
  const trimmed = noteValue.trim();
  await queueAction(() => Service.setNote(sel, selKey!, trimmed));
  savedNote = trimmed;
  noteValue = trimmed;
  noteDirty = false;
  renderInsp();
}

// ---- writing --------------------------------------------------------------
//
// 软件、按键、删除都是点一下就写盘；标记文字要点「保存标记」才写。
// 写文件排队，避免连续点击时后到的覆盖先到的。

let flashUntil = 0;
let writeChain: Promise<void> = Promise.resolve();

async function clearGesture(layerID: string, key: string) {
  if (key === "@single") await Service.clearOnRelease(layerID);
  else if (key === "@double") await Service.clearOnDoubleTap(layerID);
  else await Service.deleteBinding(layerID, key);
}

async function writeGesture(layerID: string, key: string, kind: string, value: string) {
  if (kind === "note" && !value.trim()) await clearGesture(layerID, key);
  else if (key === "@single") await Service.setOnRelease(layerID, kind, value);
  else if (key === "@double") await Service.setOnDoubleTap(layerID, kind, value);
  else await Service.setBinding(layerID, key, kind, value);
  flashUntil = Date.now() + 1200;
  await refresh();
  setTimeout(() => document.querySelector(".effect .done")?.classList.remove("show"), 1200);
}

function focusEditor(tv: HTMLInputElement | HTMLTextAreaElement, at?: number | null) {
  tv.focus();
  const pos = Math.min(at ?? tv.value.length, tv.value.length);
  tv.setSelectionRange(pos, pos);
}

function queueAction(fn: () => Promise<unknown>) {
  writeChain = writeChain
    .then(async () => {
      await fn();
      flashUntil = Date.now() + 1200;
      await refresh();
      setTimeout(() => document.querySelector(".effect .done")?.classList.remove("show"), 1200);
    })
    .catch(() => {});
  return writeChain;
}

function queueWrite(layerID: string, key: string, kind: string, value: string) {
  writeChain = writeChain.then(() => writeGesture(layerID, key, kind, value)).catch(() => {});
  return writeChain;
}

// ---- actions --------------------------------------------------------------

async function refresh() {
  const next = await Service.view();
  const first = next.rows.find((r) => r.kind === "hold") ?? next.rows.find((r) => r.kind !== "divider");
  const hadSel = sel !== "";
  view = next;
  if (!sel || !next.rows.some((r) => r.id === sel)) {
    // 只有首次打开、或者选中的行真的没了，才换到别的层
    sel = hadSel ? (first?.id ?? "") : (first?.id ?? "");
    selKey = null;
  }
  render();
}

// ---- app picker -----------------------------------------------------------
//
// The picker lists the apps installed right now and filters them in the page,
// the way Spotlight and Alfred do it: an empty field is every installed app in
// alphabetical order, typing only narrows it. Go reads the disk for every panel
// that opens (prewarmed the moment a key is chosen), so an app installed while
// MyCast runs is in the list.

let pickAt = -1;
let appsList: AppInfo[] | null = null;
let appsError = false;
// 面板换过一次之后，旧面板的答案不能再盖住新列表。
let appsRead = 0;
let iconIO: IntersectionObserver | null = null;

/** Prefix matches first, then the rest, each already alphabetical. */
function filteredApps(): AppInfo[] {
  const all = appsList ?? [];
  const needle = appQuery.trim().toLowerCase();
  if (!needle) return all;
  const starts: AppInfo[] = [];
  const rest: AppInfo[] = [];
  for (const a of all) {
    const name = a.name.toLowerCase();
    if (name.startsWith(needle)) starts.push(a);
    else if (name.includes(needle)) rest.push(a);
  }
  return [...starts, ...rest];
}

function paintResults() {
  const box = document.getElementById("results");
  if (!box) return;
  iconIO?.disconnect();
  if (appsError) {
    box.innerHTML = `<div class="empty">读取应用列表失败</div>`;
    return;
  }
  if (!appsList) {
    box.innerHTML = `<div class="empty">正在读取应用列表…</div>`;
    return;
  }
  const list = filteredApps();
  if (!list.length) {
    box.innerHTML = `<div class="empty">没有匹配的应用</div>`;
    return;
  }
  if (pickAt >= list.length) pickAt = list.length - 1;
  // 当前绑定的软件在列表里标出来，选完不用靠保存按钮确认。
  const bound = selKey ? bindingFor(selKey) : undefined;
  const curApp = bound?.type === "app" ? bound.bundleID ?? "" : "";
  box.innerHTML = list
    .map((a, i) => {
      const cls = `r${i === pickAt ? " on" : ""}${a.id === curApp ? " cur" : ""}`;
      const mark = a.id === curApp ? `<span class="pick">当前</span>` : "";
      return `<div class="${cls}" data-pick="${esc(a.id)}" data-name="${esc(a.name)}"><img data-icon="${esc(a.id)}" alt=""><span class="rn">${esc(a.name)}</span>${mark}</div>`;
    })
    .join("");
  // 图标按需来：一次只取滚动到附近的那几行，不为整份列表排队。
  const io = new IntersectionObserver(
    (entries) => {
      for (const entry of entries) {
        if (!entry.isIntersecting) continue;
        const img = entry.target as HTMLImageElement;
        io.unobserve(img);
        void Service.icon(img.dataset.icon ?? "")
          .then((url) => {
            if (url) img.src = url;
          })
          .catch(() => {});
      }
    },
    { root: box, rootMargin: "160px" },
  );
  iconIO = io;
  box.querySelectorAll("img[data-icon]").forEach((img) => io.observe(img));
}

async function loadApps() {
  const read = ++appsRead;
  // 先用上一份列表画着，读到新的再换：等待时不闪空白。
  appsError = false;
  paintResults();
  try {
    const list = await Service.apps("");
    if (read !== appsRead) return;
    appsList = list.slice().sort((a, b) => a.name.localeCompare(b.name));
    appsError = false;
    revalidateIcons();
  } catch {
    if (read !== appsRead) return;
    // 读失败时留着上一份列表，它比空列表有用。
    if (!appsList) appsError = true;
  }
  paintResults();
}

function chooseApp(a: AppInfo) {
  pickAt = -1;
  if (!selKey) return;
  // 名字和图标都先从这份列表里取，不必等 Go 再回答一次。
  names.set(a.id, a.name);
  void queueWrite(sel, selKey, "app", a.id);
}

function chooseKey(id: string) {
  const r = layer();
  if (!r) return;
  selKey = id;
  const act = bindingFor(id);
  draft.kind = act?.type === "app" ? "app" : act?.type === "key" ? "key" : act?.type === "block" ? "block" : "default";
  appQuery = "";
  const text = (act?.text ?? "").trim();
  noteValue = text;
  savedNote = text;
  noteDirty = false;
  resetKeyDraft(act ?? undefined);
  pickAt = -1;
  // 面板马上要打开，先让 Go 去读一次已装的软件，列表不用等它。
  void Service.prewarmApps();
  render();
}

sheetHost.addEventListener("click", async (e) => {
  const t = e.target as HTMLElement;
  const modBtn = t.closest("[data-mod]") as HTMLElement | null;
  if (modBtn) {
    const id = modBtn.dataset.mod!;
    pending.has(id) ? pending.delete(id) : pending.add(id);
    renderSheet();
    return;
  }
  if (t.classList.contains("overlay")) {
    addOpen = false;
    renderSheet();
    return;
  }
  const act = (t.closest("[data-act]") as HTMLElement | null)?.dataset.act;
  if (!act) return;
  if (act === "cancel-add") {
    addOpen = false;
    pending = new Set();
    renderSheet();
  } else if (act === "pick-hold") {
    addStep = "mods";
    renderSheet();
  } else if (act === "back-kind") {
    addStep = "kind";
    renderSheet();
  } else if (act === "add-divider") {
    await Service.insertDivider("");
    addOpen = false;
    renderSheet();
    await refresh();
  } else if (act === "create-layer") {
    if (pending.size === 0) return;
    const id = await Service.addLayer([...pending]);
    addOpen = false;
    pending = new Set();
    sel = id;
    selKey = null;
    renderSheet();
    await refresh();
  }
});

rail.addEventListener("click", async (e) => {
  const t = e.target as HTMLElement;
  const lrow = t.closest(".lrow") as HTMLElement | null;
  if (lrow) {
    sel = lrow.dataset.id!;
    selKey = null;
    render();
    return;
  }
  const act = (t.closest("[data-act]") as HTMLElement | null)?.dataset.act;
  if (act === "open-add") {
    addOpen = true;
    addStep = "kind";
    pending = new Set();
    renderSheet();
  }
});

// 拖拽：按下后移动 5px 才算开始，一份克隆跟着指针，落点画一条线，
// 松手才真正改动数据。用指针事件而不是 HTML5 拖放：后者在 WebKit 里
// 起步有延迟、拖影无法控制、也没有落点提示。
let drag: {
  id: string;
  row: HTMLElement;
  startX: number;
  startY: number;
  active: boolean;
  ghost: HTMLElement | null;
  offsetY: number;
} | null = null;

function railRows(): HTMLElement[] {
  return [...rail.querySelectorAll<HTMLElement>(".lrow, .sect")];
}

function rowId(el: HTMLElement): string {
  return el.dataset.id ?? el.dataset.drag ?? "";
}

function dropIndexAt(clientY: number, movingId: string): { index: number; y: number } {
  const rows = railRows().filter((el) => rowId(el) !== movingId);
  for (const el of rows) {
    const r = el.getBoundingClientRect();
    if (clientY < r.top + r.height / 2) {
      return { index: view!.rows.findIndex((x) => x.id === rowId(el)), y: r.top };
    }
  }
  const last = rows[rows.length - 1];
  if (!last) return { index: 0, y: 0 };
  const r = last.getBoundingClientRect();
  const lastIndex = view!.rows.findIndex((x) => x.id === rowId(last));
  return { index: lastIndex + 1, y: r.bottom };
}

function showLine(y: number) {
  let line = document.querySelector<HTMLElement>(".drop-line");
  if (!line) {
    line = document.createElement("div");
    line.className = "drop-line";
    document.body.appendChild(line);
  }
  line.style.top = `${y - 1}px`;
  line.style.left = "10px";
  line.style.right = `${innerWidth - rail.getBoundingClientRect().right + 8}px`;
}

function hideLine() {
  document.querySelector(".drop-line")?.remove();
}

rail.addEventListener("pointerdown", (e) => {
  const row = (e.target as HTMLElement).closest<HTMLElement>(".lrow, .sect");
  if (!row || e.button !== 0) return;
  e.preventDefault(); // 否则拖动会把行里的文字选中
  drag = {
    id: rowId(row),
    row,
    startX: e.clientX,
    startY: e.clientY,
    active: false,
    ghost: null,
    offsetY: e.clientY - row.getBoundingClientRect().top,
  };
  row.setPointerCapture(e.pointerId);
});

rail.addEventListener("pointermove", (e) => {
  if (!drag) return;
  if (!drag.active) {
    if (Math.abs(e.clientY - drag.startY) < 5 && Math.abs(e.clientX - drag.startX) < 5) return;
    // 开始拖：把行调淡，做一份跟着指针的克隆
    drag.active = true;
    const rect = drag.row.getBoundingClientRect();
    const ghost = drag.row.cloneNode(true) as HTMLElement;
    ghost.classList.add("ghost-row");
    ghost.classList.remove("on");
    ghost.style.width = `${rect.width}px`;
    ghost.style.height = `${rect.height}px`;
    ghost.style.userSelect = "none";
    document.body.appendChild(ghost);
    drag.ghost = ghost;
    drag.row.classList.add("dragging-src");
    // 关掉选字并清掉已经选中的部分：克隆里带着选中会渲染成蓝块
    document.body.classList.add("dragging");
    window.getSelection()?.removeAllRanges();
  }
  if (drag.ghost) {
    const rect = drag.row.getBoundingClientRect();
    drag.ghost.style.left = `${rect.left}px`;
    drag.ghost.style.top = `${e.clientY - drag.offsetY}px`;
  }
  const { y } = dropIndexAt(e.clientY, drag.id);
  showLine(y);
});

window.addEventListener("pointerup", async (e) => {
  const d = drag;
  drag = null;
  document.body.classList.remove("dragging");
  // 只有真的拖过才清选区：普通点击和窗口失焦也走这里，那时清掉输入框的光标。
  if (d) window.getSelection()?.removeAllRanges();
  hideLine();
  if (!d) return;
  d.ghost?.remove();
  d.row.classList.remove("dragging-src");
  if (!d.active || !view) return;

  const { index } = dropIndexAt(e.clientY, d.id);
  const ids = view.rows.map((x) => x.id);
  const from = ids.indexOf(d.id);
  if (from < 0) return;
  const target = index > from ? index - 1 : index;
  if (target === from) return;
  await Service.moveTo(d.id, target);
  await refresh();
});

function cancelDrag() {
  const d = drag;
  d?.ghost?.remove();
  d?.row.classList.remove("dragging-src");
  drag = null;
  document.body.classList.remove("dragging");
  if (d) window.getSelection()?.removeAllRanges();
  hideLine();
}

window.addEventListener("pointercancel", cancelDrag);
window.addEventListener("blur", cancelDrag);
// 窗口重新拿到焦点时，把光标还给还开着的搜索框。
window.addEventListener("focus", () => {
  if (!selKey) return;
  if (draft.kind !== "app") return;
  activeEditor()?.focus();
});

document.addEventListener("keydown", (e) => {
  if (e.key === "Escape" && drag?.active) cancelDrag();
});

rail.addEventListener("contextmenu", (e) => {
  const target = e.target as HTMLElement;
  const layer = target.closest<HTMLElement>(".lrow");
  const divider = target.closest<HTMLElement>(".sect");
  if (!layer && !divider) return;
  e.preventDefault();

  if (divider) {
    const id = divider.dataset.drag ?? "";
    if (!id) return;
    menu(e as MouseEvent, [
      { label: "删除分节线", danger: true, run: () => Service.removeItem(id) },
    ]);
    return;
  }

  const id = layer!.dataset.id ?? "";
  if (!id) return;
  menu(e as MouseEvent, [
    { label: "上移", run: () => Service.moveItem(id, -1) },
    { label: "下移", run: () => Service.moveItem(id, 1) },
    { divider: true },
    { label: "在上方插入分节线", run: () => Service.insertDivider(id) },
    { divider: true },
    { label: "删除", danger: true, run: () => Service.removeItem(id) },
  ]);
});

board.addEventListener("click", (e) => {
  const t = e.target as HTMLElement;
  const k = t.closest("[data-key]") as HTMLElement | null;
  if (k) {
    chooseKey(k.dataset.key!);
    return;
  }
  // 点键盘区空白处取消选中，右栏回到操作说明。滑块和手势键帽本身不算空白。
  if (t.closest(".slider-row, .g, .gesture")) return;
  if (selKey) {
    selKey = null;
    render();
  }
});

insp.addEventListener("click", async (e) => {
  const t = e.target as HTMLElement;
  // 点面板的空白处也回到文本框：输入框没拿到焦点时，按键会被系统当成
  // 没人处理的键，变成叮叮叮的提示音。
  if (selKey && !t.closest("[data-act],[data-kind],[data-pick],[data-keymod],[data-target-key],[data-blocked],input,textarea")) {
    activeEditor()?.focus();
  }
  const kindBtn = t.closest("[data-kind]") as HTMLElement | null;
  if (kindBtn) {
    const next = kindBtn.dataset.kind as typeof draft.kind;
    if (!selKey || next === draft.kind) return;
    draft.kind = next;
    pickAt = -1;
    if (next === "key") {
      const binding = bindingFor(selKey);
      resetKeyDraft(binding ?? undefined);
    }
    renderInsp();
    return;
  }
  const targetMod = (t.closest("[data-keymod]") as HTMLElement | null)?.dataset.keymod;
  if (targetMod) {
    if (keyMods.has(targetMod)) keyMods.delete(targetMod);
    else keyMods.add(targetMod);
    renderInsp();
    return;
  }
  const targetKey = (t.closest("[data-target-key]") as HTMLElement | null)?.dataset.targetKey;
  if (targetKey) {
    if (!selKey) return;
    keyTarget = targetKey;
    const value = keyValue();
    if (value) {
      void queueWrite(sel, selKey, "key", value);
    }
    renderInsp();
    return;
  }
  const rowEl = t.closest("[data-pick]") as HTMLElement | null;
  if (rowEl) {
    chooseApp({ id: rowEl.dataset.pick!, name: rowEl.dataset.name ?? "" });
    return;
  }
  const act = (t.closest("[data-act]") as HTMLElement | null)?.dataset.act;
  if (!act || !selKey) return;
  if (act === "save-note") {
    await saveCurrentNote();
  } else if (act === "block-key") {
    await queueWrite(sel, selKey, "block", noteValue.trim());
  } else if (act === "unblock-key" || act === "reset-action") {
    await queueAction(() => Service.resetAction(sel, selKey!));
  } else if (act === "delete") {
    await clearGesture(sel, selKey);
    selKey = null;
    await refresh();
  }
});

// ---- custom tooltip -------------------------------------------------------

const tipEl = document.createElement("div");
tipEl.className = "tip";
document.body.appendChild(tipEl);

let tipTarget: HTMLElement | null = null;
let tipTimer: number | null = null;
let tipOpen = false;

function hideTip() {
  if (tipTimer !== null) {
    clearTimeout(tipTimer);
    tipTimer = null;
  }
  tipTarget = null;
  tipOpen = false;
  tipEl.classList.remove("show");
}

function showTip(el: HTMLElement) {
  const text = el.dataset.tip;
  if (!text || !el.isConnected) {
    hideTip();
    return;
  }
  tipEl.textContent = text;
  tipEl.style.left = "0px";
  tipEl.style.top = "0px";
  const r = el.getBoundingClientRect();
  const tr = tipEl.getBoundingClientRect();
  const margin = 8;
  let left = r.left + r.width / 2 - tr.width / 2;
  left = Math.max(margin, Math.min(innerWidth - tr.width - margin, left));
  let top = r.top - tr.height - 7;
  if (top < margin) top = r.bottom + 7;
  tipEl.style.left = `${Math.round(left)}px`;
  tipEl.style.top = `${Math.round(top)}px`;
  tipEl.classList.add("show");
  tipOpen = true;
}

document.addEventListener("pointerover", (e) => {
  if (drag?.active) return;
  const el = (e.target as HTMLElement | null)?.closest<HTMLElement>("[data-tip]");
  if (!el) {
    if (tipTarget) hideTip();
    return;
  }
  if (el === tipTarget) return;
  tipTarget = el;
  if (tipTimer !== null) clearTimeout(tipTimer);
  if (tipOpen) {
    showTip(el);
  } else {
    tipTimer = window.setTimeout(() => {
      tipTimer = null;
      if (tipTarget === el) showTip(el);
    }, 220);
  }
});

document.addEventListener("pointerout", (e) => {
  if (!tipTarget) return;
  const to = (e.relatedTarget as HTMLElement | null)?.closest<HTMLElement>("[data-tip]");
  if (to === tipTarget) return;
  if (!to) hideTip();
});

document.addEventListener("pointerdown", hideTip);
window.addEventListener("blur", hideTip);
document.addEventListener("scroll", hideTip, true);

// ---- a menu drawn by us, not the system's ---------------------------------

function menu(at: MouseEvent, items: { label?: string; danger?: boolean; divider?: boolean; run?: () => unknown }[]) {
  document.querySelector(".menu")?.remove();
  const m = document.createElement("div");
  m.className = "menu";
  for (const it of items) {
    if (it.divider) {
      const hr = document.createElement("div");
      hr.className = "hr";
      m.appendChild(hr);
      continue;
    }
    const d = document.createElement("div");
    d.textContent = it.label ?? "";
    if (it.danger) d.className = "danger";
    d.onclick = async () => {
      m.remove();
      await it.run?.();
      await refresh();
    };
    m.appendChild(d);
  }
  document.body.appendChild(m);
  const rect = m.getBoundingClientRect();
  m.style.left = `${Math.min(at.clientX, innerWidth - rect.width - 8)}px`;
  m.style.top = `${Math.min(at.clientY, innerHeight - rect.height - 8)}px`;
  const close = (ev: MouseEvent) => {
    if (!m.contains(ev.target as Node)) {
      m.remove();
      document.removeEventListener("mousedown", close);
    }
  };
  setTimeout(() => document.addEventListener("mousedown", close), 0);
}

// ---- start ----------------------------------------------------------------

document.addEventListener("keydown", (e) => {
  if (e.key === "Escape") {
    if (addOpen) {
      addOpen = false;
      renderSheet();
    } else if (selKey) {
      selKey = null;
      render();
    }
    return;
  }
  // 文本框开着、焦点却不在它身上：这一下也交给它。拦掉默认动作是为了不让
  // 系统把这次按键当成没人处理，响一声提示音；字符本身丢掉，下一次按键就
  // 正常落进框里。
  if (!selKey || e.metaKey || e.ctrlKey || e.altKey) return;
  if (draft.kind !== "app") return;
  const editor = activeEditor() as HTMLInputElement | null;
  if (!editor) return;
  const target = e.target;
  if (target === editor || (target instanceof HTMLElement && target.closest("input,textarea,[contenteditable]"))) return;
  e.preventDefault();
  editor.focus();
});

(async () => {
  // 让侧栏的名字先到，图标随后补上
  view = await Service.view();
  for (const r of view.rows) {
    for (const act of Object.values(r.keys ?? {})) {
      if (act?.type === "app" && act.bundleID) {
        const n = await Service.name(act.bundleID);
        names.set(act.bundleID, n);
      }
    }
  }
  await refresh();
})();
