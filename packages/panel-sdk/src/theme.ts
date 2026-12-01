export interface PanelThemeStyleEntry {
  fg?: string;
  bg?: string;
  bold?: boolean;
  dim?: boolean;
  italic?: boolean;
  underline?: boolean;
  strike?: boolean;
  reverse?: boolean;
}

export interface PanelThemeSnapshotInput {
  active?: string;
  appearance?: "dark" | "light" | string;
  dark?: string;
  light?: string;
  preference?: string;
  revision: number;
  styles: Record<string, PanelThemeStyleEntry>;
  syntax?: string;
  icons?: Record<string, unknown>;
  component?: unknown;
}

export interface SanitizedThemeSnapshot {
  active?: string;
  appearance: "dark" | "light";
  dark?: string;
  light?: string;
  preference?: string;
  revision: number;
  styles: Record<string, PanelThemeStyleEntry>;
  syntax?: string;
  icons: Record<string, string>;
}

const HEX_COLOR_RE = /^#(?:[0-9a-fA-F]{3,4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$/;
const SAFE_STYLE_KEY_RE = /^[a-zA-Z0-9_-]{1,128}$/;
const FORBIDDEN_OBJECT_KEYS = new Set(["__proto__", "constructor", "prototype"]);
const STYLE_TAG_ID = "mare-panel-theme-styles";

function isSafeThemeKey(key: string): boolean {
  return SAFE_STYLE_KEY_RE.test(key) && !FORBIDDEN_OBJECT_KEYS.has(key);
}

function setOwnDataProperty<T>(obj: Record<string, T>, key: string, value: T): void {
  Object.defineProperty(obj, key, {
    value,
    enumerable: true,
    configurable: true,
    writable: true,
  });
}

function sanitizeHexColor(raw: unknown): string | undefined {
  if (typeof raw !== "string") return undefined;
  const trimmed = raw.trim();
  return HEX_COLOR_RE.test(trimmed) ? trimmed : undefined;
}

/**
 * Project a `ThemeSnapshot` into the iframe-safe token subset:
 * active/appearance/revision, validated `#hex` colors + boolean style flags, and plain-text icons.
 * Drops raw CSS, HTML, prototype-polluting keys, and `component` WireNodes.
 */
export function sanitizeThemeSnapshot(
  raw: PanelThemeSnapshotInput | SanitizedThemeSnapshot | null | undefined,
): SanitizedThemeSnapshot | null {
  if (!raw || typeof raw !== "object") return null;
  if (typeof raw.revision !== "number" || !Number.isFinite(raw.revision)) return null;

  const styles: Record<string, PanelThemeStyleEntry> = {};
  if (raw.styles && typeof raw.styles === "object") {
    for (const [key, entry] of Object.entries(raw.styles)) {
      if (!isSafeThemeKey(key) || !entry || typeof entry !== "object") continue;
      const clean: PanelThemeStyleEntry = {};
      const fg = sanitizeHexColor(entry.fg);
      const bg = sanitizeHexColor(entry.bg);
      if (fg) clean.fg = fg;
      if (bg) clean.bg = bg;
      if (entry.bold === true) clean.bold = true;
      if (entry.dim === true) clean.dim = true;
      if (entry.italic === true) clean.italic = true;
      if (entry.underline === true) clean.underline = true;
      if (entry.strike === true) clean.strike = true;
      if (entry.reverse === true) clean.reverse = true;
      if (Object.keys(clean).length > 0) {
        setOwnDataProperty(styles, key, Object.freeze(clean));
      }
    }
  }

  const icons: Record<string, string> = {};
  if (raw.icons && typeof raw.icons === "object") {
    for (const [key, val] of Object.entries(raw.icons)) {
      if (isSafeThemeKey(key) && typeof val === "string") {
        setOwnDataProperty(icons, key, val);
      }
    }
  }

  return Object.freeze({
    ...(typeof raw.active === "string" ? { active: raw.active } : {}),
    appearance: raw.appearance === "light" ? "light" : "dark",
    ...(typeof raw.dark === "string" ? { dark: raw.dark } : {}),
    ...(typeof raw.light === "string" ? { light: raw.light } : {}),
    ...(typeof raw.preference === "string" ? { preference: raw.preference } : {}),
    revision: raw.revision,
    styles: Object.freeze(styles),
    ...(typeof raw.syntax === "string" ? { syntax: raw.syntax } : {}),
    icons: Object.freeze(icons),
  });
}

function parseHexRgb(hex: string): { r: number; g: number; b: number } | null {
  const h = hex.trim().replace(/^#/, "");
  if (h.length === 3 || h.length === 4) {
    const r = parseInt(h[0]! + h[0]!, 16);
    const g = parseInt(h[1]! + h[1]!, 16);
    const b = parseInt(h[2]! + h[2]!, 16);
    return Number.isNaN(r + g + b) ? null : { r, g, b };
  }
  if (h.length === 6 || h.length === 8) {
    const r = parseInt(h.slice(0, 2), 16);
    const g = parseInt(h.slice(2, 4), 16);
    const b = parseInt(h.slice(4, 6), 16);
    return Number.isNaN(r + g + b) ? null : { r, g, b };
  }
  return null;
}

function srgbToLinear(c255: number): number {
  const c = c255 / 255;
  return c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
}

function hexLuminance(hex: string | undefined): number | null {
  if (!hex) return null;
  const rgb = parseHexRgb(hex);
  if (!rgb) return null;
  return (
    0.2126 * srgbToLinear(rgb.r) +
    0.7152 * srgbToLinear(rgb.g) +
    0.0722 * srgbToLinear(rgb.b)
  );
}

export function hexToOklch(hex: string): string | undefined {
  const rgb = parseHexRgb(hex);
  if (!rgb) return undefined;
  const r = srgbToLinear(rgb.r);
  const g = srgbToLinear(rgb.g);
  const b = srgbToLinear(rgb.b);

  const l = Math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
  const m = Math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
  const s = Math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);

  const L = 0.2104542553 * l + 0.793617785 * m - 0.0040720468 * s;
  const a = 1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s;
  const bk = 0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s;

  const C = Math.hypot(a, bk);
  let H = (Math.atan2(bk, a) * 180) / Math.PI;
  if (H < 0) H += 360;

  return `oklch(${Math.max(0, Math.min(1, L)).toFixed(4)} ${C.toFixed(4)} ${C < 0.0005 ? "0" : H.toFixed(2)})`;
}

export function resolvePanelAppearance(
  theme: SanitizedThemeSnapshot | null | undefined,
): "dark" | "light" {
  if (!theme) return "dark";
  if (theme.appearance === "light") return "light";
  const codeBgLum = hexLuminance(sanitizeHexColor(theme.styles?.MareCodeBlock?.bg));
  if (codeBgLum !== null) {
    if (codeBgLum > 0.45) return "light";
    if (codeBgLum < 0.25) return "dark";
  }
  const selBgLum = hexLuminance(
    sanitizeHexColor(theme.styles?.MareUserMessage?.bg ?? theme.styles?.MareSelection?.bg),
  );
  if (selBgLum !== null && selBgLum > 0.45) return "light";
  const mutedLum = hexLuminance(
    sanitizeHexColor(theme.styles?.MareMuted?.fg ?? theme.styles?.MareText?.fg),
  );
  if (mutedLum !== null && mutedLum < 0.25) return "light";
  return theme.appearance === "light" ? "light" : "dark";
}

export function buildPanelThemeStylesheet(theme: SanitizedThemeSnapshot): string {
  const appearance = resolvePanelAppearance(theme);
  const isLight = appearance === "light";
  const vars: string[] = [];

  for (const [name, entry] of Object.entries(theme.styles)) {
    if (!isSafeThemeKey(name)) continue;
    const fg = sanitizeHexColor(entry.fg);
    const bg = sanitizeHexColor(entry.bg);
    if (fg) vars.push(`  --mare-${name}-fg: ${fg};`);
    if (bg) vars.push(`  --mare-${name}-bg: ${bg};`);
  }

  const styleOklch = (name: string, channel: "fg" | "bg"): string | undefined => {
    const raw = sanitizeHexColor(theme.styles?.[name]?.[channel]);
    return raw ? hexToOklch(raw) : undefined;
  };

  const accentOk =
    styleOklch("MareAccent", "fg") ??
    styleOklch("MareTitle", "fg") ??
    (isLight ? "oklch(0.49 0.16 212)" : "oklch(0.74 0.145 205)");
  const codeBgOk =
    styleOklch("MareCodeBlock", "bg") ??
    (isLight ? "oklch(0.958 0.006 250)" : "oklch(0.145 0.014 252)");
  const fgOk =
    styleOklch("MareText", "fg") ??
    (isLight ? "oklch(0.21 0.018 252)" : "oklch(0.92 0.012 248)");
  const bgApp = isLight
    ? `color-mix(in oklch, ${codeBgOk} 28%, oklch(0.985 0.003 250))`
    : `color-mix(in oklch, ${codeBgOk} 82%, oklch(0.16 0.014 252))`;
  const bgSurface = isLight
    ? `oklch(0.998 0.002 250)`
    : `color-mix(in oklch, ${bgApp} 92%, white)`;
  const bgElevated = isLight
    ? `color-mix(in oklch, ${codeBgOk} 54%, white)`
    : `color-mix(in oklch, ${bgApp} 84%, white)`;
  const bgHover = isLight
    ? `color-mix(in oklch, ${codeBgOk} 76%, white)`
    : `color-mix(in oklch, ${bgApp} 76%, white)`;
  const mutedOk =
    styleOklch("MareMuted", "fg") ?? `color-mix(in oklch, ${fgOk} 76%, ${bgApp})`;
  const dimOk =
    styleOklch("MareDim", "fg") ?? `color-mix(in oklch, ${fgOk} 62%, ${bgApp})`;
  const borderSeedOk =
    styleOklch("MareBorder", "fg") ?? `color-mix(in oklch, ${fgOk} 26%, ${bgApp})`;
  const onColorOk =
    styleOklch("MareModeReadOnly", "fg") ??
    (isLight ? "oklch(0.99 0.002 250)" : "oklch(0.15 0.02 220)");
  const successOk =
    styleOklch("MareSuccess", "fg") ??
    (isLight ? "oklch(0.47 0.14 156)" : "oklch(0.78 0.135 156)");
  const warningOk =
    styleOklch("MareWarning", "fg") ??
    (isLight ? "oklch(0.56 0.15 72)" : "oklch(0.83 0.13 78)");
  const dangerOk =
    styleOklch("MareError", "fg") ??
    (isLight ? "oklch(0.52 0.19 18)" : "oklch(0.71 0.175 18)");
  const infoOk =
    styleOklch("MareInfo", "fg") ??
    styleOklch("MareLink", "fg") ??
    (isLight ? "oklch(0.50 0.14 232)" : "oklch(0.76 0.115 225)");

  const tokens = [
    `  --bg-app: ${bgApp};`,
    `  --bg-surface: ${bgSurface};`,
    `  --bg-elevated: ${bgElevated};`,
    `  --bg-hover: ${bgHover};`,
    `  --bg-code: ${codeBgOk};`,
    `  --border: color-mix(in oklch, ${borderSeedOk} ${isLight ? "26%" : "30%"}, ${bgApp});`,
    `  --border-strong: color-mix(in oklch, ${borderSeedOk} ${isLight ? "46%" : "52%"}, ${bgApp});`,
    `  --text: ${fgOk};`,
    `  --text-muted: ${mutedOk};`,
    `  --text-dim: ${dimOk};`,
    `  --accent: ${accentOk};`,
    `  --accent-fg: ${onColorOk};`,
    `  --accent-bg: color-mix(in oklch, ${accentOk} 15%, transparent);`,
    `  --info: ${infoOk};`,
    `  --success: ${successOk};`,
    `  --success-bg: color-mix(in oklch, ${successOk} 14%, transparent);`,
    `  --warning: ${warningOk};`,
    `  --warning-bg: color-mix(in oklch, ${warningOk} 14%, transparent);`,
    `  --danger: ${dangerOk};`,
    `  --danger-bg: color-mix(in oklch, ${dangerOk} 14%, transparent);`,
  ];

  return `:where(:root[data-mare-appearance="${appearance}"]) {\n${vars.join("\n")}\n${tokens.join("\n")}\n}\n`;
}

export function applyPanelThemeToDocument(
  theme: SanitizedThemeSnapshot | null | undefined,
  doc: Document | undefined = typeof document !== "undefined" ? document : undefined,
): void {
  if (!doc || !theme) return;
  const appearance = resolvePanelAppearance(theme);
  doc.documentElement.dataset.mareAppearance = appearance;
  doc.documentElement.style.colorScheme = appearance;

  let tag = doc.getElementById(STYLE_TAG_ID) as HTMLStyleElement | null;
  if (!tag) {
    tag = doc.createElement("style");
    tag.id = STYLE_TAG_ID;
    doc.head?.appendChild(tag);
  }
  const key = `${theme.revision}:${appearance}:${theme.active ?? ""}`;
  if (tag.dataset.themeKey === key && tag.textContent) return;
  tag.dataset.themeKey = key;
  tag.textContent = buildPanelThemeStylesheet(theme);
}
