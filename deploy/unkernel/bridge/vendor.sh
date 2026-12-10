#!/usr/bin/env bash
set -euo pipefail

# Builds and vendors all 100% offline web assets for Capystore's Unkernel
# compute bridge and xterm.js interactive terminal into:
#   apple/Cobalt/Resources/Unkernel/
#
# Zero runtime external CDN dependencies and zero source-map 404s.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
SRC_DIR="${SCRIPT_DIR}/src"
OUT_DIR="${REPO_ROOT}/apple/Cobalt/Resources/Unkernel"
VENDOR_DIR="${OUT_DIR}/vendor"
FONTS_SRC="${REPO_ROOT}/apple/Cobalt/Resources/Fonts"
FONTS_OUT="${OUT_DIR}/fonts"

mkdir -p "${VENDOR_DIR}/_chunks" "${FONTS_OUT}"

# 1. Ensure xterm npm packages are installed
if [[ ! -d "${SCRIPT_DIR}/node_modules/@xterm/xterm" || ! -d "${SCRIPT_DIR}/node_modules/@xterm/addon-fit" ]]; then
  echo "Installing @xterm/xterm and @xterm/addon-fit..."
  if command -v bun >/dev/null 2>&1; then
    bun install --cwd "${SCRIPT_DIR}"
  else
    npm install --prefix "${SCRIPT_DIR}"
  fi
fi

# 2. Wrap @xterm/xterm & @xterm/addon-fit UMD bundles as clean standalone ES modules
echo "Generating browser ESM wrappers for @xterm/xterm and @xterm/addon-fit..."
node -e '
const fs = require("node:fs");
const [xtermSrc, xtermDst, fitSrc, fitDst, cssSrc, cssDst] = process.argv.slice(1);

function stripSourceMap(code) {
  return code.replace(/\n?\/\/# sourceMappingURL=.*$/m, "").trim();
}

const xtermUmd = stripSourceMap(fs.readFileSync(xtermSrc, "utf8"));
const xtermEsm = [
  "// Vendored @xterm/xterm (MIT License; see LICENSE-xterm)",
  "const _mod = { exports: {} };",
  "(function (module, exports, define) {",
  xtermUmd,
  "})(_mod, _mod.exports, undefined);",
  "export const Terminal = _mod.exports.Terminal;",
  "export default _mod.exports;",
  "",
].join("\n");
fs.writeFileSync(xtermDst, xtermEsm, "utf8");

const fitUmd = stripSourceMap(fs.readFileSync(fitSrc, "utf8"));
const fitEsm = [
  "// Vendored @xterm/addon-fit (MIT License; see LICENSE-xterm-addon-fit)",
  "const _mod = { exports: {} };",
  "(function (module, exports, define, self) {",
  fitUmd,
  "})(_mod, _mod.exports, undefined, globalThis);",
  "export const FitAddon = _mod.exports.FitAddon;",
  "export default _mod.exports;",
  "",
].join("\n");
fs.writeFileSync(fitDst, fitEsm, "utf8");

let css = fs.readFileSync(cssSrc, "utf8");
css = css
  .replace(/https?:\/\/github\.com\/chjj\/term\.js/g, "chjj/term.js")
  .replace(/https?:\/\/bellard\.org\/jslinux\//g, "bellard.org/jslinux");
fs.writeFileSync(cssDst, css, "utf8");
' \
  "${SCRIPT_DIR}/node_modules/@xterm/xterm/lib/xterm.js" \
  "${VENDOR_DIR}/xterm.mjs" \
  "${SCRIPT_DIR}/node_modules/@xterm/addon-fit/lib/addon-fit.js" \
  "${VENDOR_DIR}/xterm-addon-fit.mjs" \
  "${SCRIPT_DIR}/node_modules/@xterm/xterm/css/xterm.css" \
  "${VENDOR_DIR}/xterm.css"

cp "${SCRIPT_DIR}/node_modules/@xterm/xterm/LICENSE" "${VENDOR_DIR}/LICENSE-xterm"
cp "${SCRIPT_DIR}/node_modules/@xterm/addon-fit/LICENSE" "${VENDOR_DIR}/LICENSE-xterm-addon-fit"

# 3. Vendor unkernel@0.3.0-261208-e33fa0c web SDK + unkernel.wasm
bash "${SCRIPT_DIR}/fetch-unkernel-wasm.sh"

# 4. Copy IBM Plex Mono fonts for offline WKWebView @font-face rendering
for ttf in IBMPlexMono-Regular.ttf IBMPlexMono-Medium.ttf IBMPlexMono-SemiBold.ttf; do
  if [[ -f "${FONTS_SRC}/${ttf}" ]]; then
    cp "${FONTS_SRC}/${ttf}" "${FONTS_OUT}/${ttf}"
  fi
done

# 5. Copy bridge & terminal HTML/ESM sources into apple/Cobalt/Resources/Unkernel/
for f in harness.html harness.mjs terminal.html terminal.mjs; do
  if [[ -f "${SRC_DIR}/${f}" ]]; then
    cp "${SRC_DIR}/${f}" "${OUT_DIR}/${f}"
  fi
done

# 6. Write reproducible vendor manifest with versions & SHA-256 digests
XTERM_VER="$(node -p "require('${SCRIPT_DIR}/node_modules/@xterm/xterm/package.json').version")"
FIT_VER="$(node -p "require('${SCRIPT_DIR}/node_modules/@xterm/addon-fit/package.json').version")"

sha256_of() {
  shasum -a 256 "$1" | awk '{print $1}'
}

cat > "${VENDOR_DIR}/manifest.json" <<EOF
{
  "unkernel": "0.3.0-261208-e33fa0c",
  "xterm": "${XTERM_VER}",
  "xtermAddonFit": "${FIT_VER}",
  "files": {
    "web.mjs": "$(sha256_of "${VENDOR_DIR}/web.mjs")",
    "_chunks/core.mjs": "$(sha256_of "${VENDOR_DIR}/_chunks/core.mjs")",
    "unkernel.wasm": "$(sha256_of "${VENDOR_DIR}/unkernel.wasm")",
    "xterm.mjs": "$(sha256_of "${VENDOR_DIR}/xterm.mjs")",
    "xterm-addon-fit.mjs": "$(sha256_of "${VENDOR_DIR}/xterm-addon-fit.mjs")",
    "xterm.css": "$(sha256_of "${VENDOR_DIR}/xterm.css")"
  }
}
EOF

echo "Vendoring complete. Bundle sizes:"
ls -lh "${OUT_DIR}" "${VENDOR_DIR}" "${VENDOR_DIR}/_chunks" "${FONTS_OUT}"
