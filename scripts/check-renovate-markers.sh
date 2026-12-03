#!/usr/bin/env bash
# Usage: bash scripts/check-renovate-markers.sh [<file>…]
# Asserts that every "# renovate:" marker Renovate's regex custom manager is
# meant to extract really is extracted by the matchStrings in renovate.json5.
# The regex and the file patterns are read from the config at run time, never
# copied here, so the check guards the config as well as the files:
#   1. The config is readable: exactly one customType: "regex" manager with
#      non-empty managerFilePatterns and matchStrings, matchStringsStrategy
#      unset or "any" (the only strategy modelled here), every file pattern in
#      /regex/ or /regex/i form (the only forms interpreted here; a glob or a
#      negated pattern fails loudly instead of being guessed at). A config this
#      check cannot read never scans nothing and passes.
#   2. The patterns still cover every apps/<app>/metadata.yaml and
#      components/<name>/component.yaml in the tree. Narrowing them would
#      shrink the scan set and the check would go green while Renovate goes blind.
#   3. Every marker line (a comment starting "# renovate: datasource=") is
#      spanned by a match and is the first marker in that span (a second marker
#      stacked over one version: is swallowed by Renovate as a plain comment
#      line). Renovate runs the regex under RE2, whose \s is ASCII-only
#      ([\t\n\f\r ]); Node's is not, so \s/\S are rewritten to RE2's classes
#      before matching (exotic whitespace inside comment text stays fine). The
#      message names the cause: a second marker, exotic whitespace, the marker's
#      own syntax (comment lines do reach version: after it), or a non-comment
#      line in between.
#   4. No marker-like comment — "# renov<word>[:] datasource=" / "depName="
#      anywhere on a line — escapes rule 3: a misspelt, capitalised or trailing
#      (after version:) marker is a Renovate non-match this check must still see.
#
# A marker Renovate cannot see fails silently (#394: a "# serge:" line between
# the marker and version: stopped 23 spec.version bumps; fixed by #409): the
# bump degrades to image-only and the catalog keeps the old version.
#
# Needs node and git on PATH (nix-shell shell.nix). With no arguments, scans
# every file git knows (tracked + untracked, gitignored excluded) that Renovate
# reads: matched by managerFilePatterns AND under apps/ or components/ (the
# packageRules scope rule disables everything else). With explicit paths, checks
# exactly those (relative to the caller's directory), failing any Renovate would
# not read; rule 2's floor is a property of the tree and is skipped. Failures are
# GitHub annotations, ::error file=<path>[,line=<n>] on stderr; exit 0 = every
# marker extracted.
set -euo pipefail

INVOKE_DIR="$PWD"
cd "$(dirname "$0")/.."
command -v node >/dev/null || { echo "::error::node is required (nix-shell shell.nix provides it)" >&2; exit 1; }
command -v git >/dev/null || { echo "::error::git is required" >&2; exit 1; }

INVOKE_DIR="$INVOKE_DIR" node - "$@" <<'NODE'
'use strict';
const fs = require('fs');
const { execFileSync } = require('child_process');
const path = require('path');

const ROOT = process.cwd();
const INVOKE_DIR = process.env.INVOKE_DIR || process.cwd();
const CONFIG = 'renovate.json5';

// --- config (rule 1) ---------------------------------------------------------
// JSON5 has no parser here: strip comments outside string literals, then walk
// the braces to the customType: "regex" object and read its two arrays.
function endOfString(src, i) { // i at the opening quote → index of the closing one
  const q = src[i];
  for (let j = i + 1; j < src.length; j++) {
    if (src[j] === '\\') j++;
    else if (src[j] === q) return j;
  }
  return src.length - 1;
}
function stripComments(src) {
  let out = '';
  for (let i = 0; i < src.length; i++) {
    const c = src[i], d = src[i + 1];
    if (c === '"' || c === "'") { // string literal — copied verbatim, backslash escapes honoured
      const j = endOfString(src, i);
      out += src.slice(i, j + 1);
      i = j;
    } else if (c === '/' && d === '/') {
      while (i < src.length && src[i] !== '\n') i++;
      out += '\n';
    } else if (c === '/' && d === '*') {
      i = src.indexOf('*/', i + 2);
      if (i < 0) break;
      i++;
      out += ' ';
    } else out += c;
  }
  return out;
}
function objectSpans(src) { // every object literal as {start, end}, strings skipped
  const stack = [], spans = [];
  for (let i = 0; i < src.length; i++) {
    const c = src[i];
    if (c === '"' || c === "'") { i = endOfString(src, i); continue; }
    if (c === '{') stack.push(i);
    else if (c === '}' && stack.length) spans.push({ start: stack.pop(), end: i });
  }
  return spans;
}
function decodeString(lit) { // a JSON5 string literal → its value ("\\S" → \S)
  try {
    if (lit[0] === '"') return JSON.parse(lit);
    // single-quoted: \' → ', a bare " → \", every other escape kept as-is
    return JSON.parse('"' + lit.slice(1, -1).replace(/\\([\s\S])|"/g, (m, c) => c === undefined ? '\\"' : c === "'" ? "'" : m) + '"');
  } catch (e) { failConfig(`cannot decode a string literal near ${lit.slice(0, 40)}…: ${e.message}`); }
}
function arrayStrings(objText, key) { // the string elements of `key: [ … ]` (quoted or bare key) in comment-stripped object text
  const m = new RegExp("\\b[\"']?" + key + "[\"']?\\s*:\\s*\\[").exec(objText);
  if (!m) return null;
  let i = m.index + m[0].length, depth = 1;
  const out = [];
  while (i < objText.length && depth > 0) {
    const c = objText[i];
    if (c === '"' || c === "'") { const j = endOfString(objText, i); out.push(decodeString(objText.slice(i, j + 1))); i = j + 1; continue; }
    if (c === '[' || c === '{') depth++;
    else if (c === ']' || c === '}') depth--;
    i++;
  }
  return out;
}
function failConfig(msg) { console.error(`::error file=${CONFIG}::${CONFIG}: ${msg}`); process.exit(1); }

let src;
try { src = fs.readFileSync(path.join(ROOT, CONFIG), 'utf8'); }
catch (e) { failConfig(`cannot read ${CONFIG}: ${e.message}`); }
const stripped = stripComments(src);
const spans = objectSpans(stripped);
const managers = [...stripped.matchAll(/\b["']?customType["']?\s*:\s*["']regex["']/g)].map(m =>
  spans.filter(s => s.start < m.index && m.index < s.end).sort((a, b) => (a.end - a.start) - (b.end - b.start))[0]).filter(Boolean);
if (managers.length === 0) failConfig('no customType: "regex" manager — nothing for this check to read');
if (managers.length > 1) failConfig(`has ${managers.length} customType: "regex" managers; this check reads exactly one`);
const manager = stripped.slice(managers[0].start, managers[0].end + 1);
const patterns = arrayStrings(manager, 'managerFilePatterns');
const matchStrings = arrayStrings(manager, 'matchStrings');
if (!patterns || patterns.length === 0) failConfig('regex custom manager has an empty managerFilePatterns');
if (!matchStrings || matchStrings.length === 0) failConfig('regex custom manager has an empty matchStrings');
// Only matchStringsStrategy "any" (the default) is modelled: one match → one dependency.
const strategy = /\b["']?matchStringsStrategy["']?\s*:\s*["']([^"']+)["']/.exec(manager);
if (strategy && strategy[1] !== 'any') failConfig(`matchStringsStrategy: "${strategy[1]}" — this check models only "any" (one match → one dependency); remove it or teach the check`);

// --- patterns → predicates (Renovate's getRegexPredicate: /body/ or /body/i, unanchored test) ---
const predicates = patterns.map(p => {
  const m = /^\/(.*)\/(i?)$/.exec(p);
  if (!m) failConfig(`managerFilePatterns: "${p}" is not a /regex/ pattern (expected /…/ or /…/i) — this check cannot evaluate it`);
  try { return { re: new RegExp(m[1], m[2]) }; }
  catch (e) { failConfig(`managerFilePatterns: "${p}" does not compile: ${e.message}`); }
});
// RE2's \s is [\t\n\f\r ]; JS's adds Unicode spaces. Rewrite \s/\S so the match
// is RE2's; the JS-semantics regex is kept only to name the cause of a miss.
const RE2_WS = '\\t\\n\\f\\r ';
function re2Whitespace(src) {
  let out = '', cls = false;
  for (let i = 0; i < src.length; i++) {
    const c = src[i];
    if (c === '\\') {
      const n = src[++i];
      if (n === 's') out += cls ? RE2_WS : `[${RE2_WS}]`;
      else if (n === 'S') {
        if (cls) failConfig('matchStrings: \\S inside a [character class] — this check cannot rewrite it to RE2 semantics');
        out += `[^${RE2_WS}]`;
      } else out += c + (n ?? '');
      continue;
    }
    if (c === '[' && !cls) cls = true;
    else if (c === ']' && cls) cls = false;
    out += c;
  }
  return out;
}
const compile = s => {
  try { return new RegExp(s, 'g'); }
  catch (e) { failConfig(`matchStrings entry does not compile: ${e.message}`); }
};
const matchers = matchStrings.map(s => compile(re2Whitespace(s)));
const jsMatchers = matchStrings.map(compile);

// --- scan set ----------------------------------------------------------------
const args = process.argv.slice(2);
// shortcut: the packageRules scope (enabled: false outside apps/ and components/)
// is mirrored here, not parsed from the config; update both if the scope moves.
const IN_SCOPE = /^(apps|components)\//;
const renovateReads = rel => IN_SCOPE.test(rel) && predicates.some(p => p.re.test(rel));
let STATUS = 0;
const bad = (rel, msg, line) => { console.error(`::error file=${rel}${line ? `,line=${line}` : ''}::${rel}: ${msg}`); STATUS = 1; };
let scanSet;
if (args.length > 0) {
  scanSet = args.map(a => {
    const abs = path.resolve(INVOKE_DIR, a);
    const rel = path.relative(ROOT, abs).split(path.sep).join('/');
    const inside = rel !== '' && !rel.startsWith('../') && rel !== '..' && !path.isAbsolute(rel);
    return { rel: inside ? rel : abs, abs };
  });
  for (const s of scanSet) {
    if (!renovateReads(s.rel)) bad(s.rel, 'Renovate does not read this file (outside apps/ or components/, or not matched by managerFilePatterns)');
  }
} else {
  let all;
  try {
    all = execFileSync('git', ['ls-files', '-z', '--cached', '--others', '--exclude-standard'], { cwd: ROOT, encoding: 'utf8', maxBuffer: 64 << 20 })
      .split('\0').filter(f => f && fs.existsSync(path.join(ROOT, f)));
  } catch (e) { console.error(`::error::git ls-files failed: ${e.message}`); process.exit(1); }
  scanSet = all.filter(renovateReads).map(f => ({ rel: f, abs: path.join(ROOT, f) }));
  // floor (rule 2): the two paths are a floor on the config, not the scan set
  for (const f of all) {
    if (/^apps\/[^/]+\/metadata\.yaml$/.test(f) || /^components\/[^/]+\/component\.yaml$/.test(f)) {
      if (!scanSet.some(s => s.rel === f)) {
        console.error(`::error file=${f}::renovate.json5 managerFilePatterns no longer covers ${f}`);
        STATUS = 1;
      }
    }
  }
}

// --- per file (rules 3–4) ------------------------------------------------------
const MARKER_AT = /^[ \t]*# renovate: datasource=/; // Renovate's own literal prefix, case-sensitive
const NEAR = /#[ \t]*renov\w*[ \t]*:?[ \t]*(datasource|depName)[ \t]*=/i; // unanchored: anywhere on the line
const NOT_EXTRACTED = "'# renovate:' marker is not extracted by renovate.json5 matchStrings";
// Do the lines after a marker reach version: through comment/blank lines only?
// Then the marker's own text is what broke the match, not what follows it.
function commentLinesReachVersion(lines, after) {
  for (let i = after; i < lines.length; i++) {
    if (/^[ \t\f\r]*(#|$)/.test(lines[i])) continue; // blank, whitespace-only (incl. CRLF) or comment
    return /^[ \t]*version:/.test(lines[i]);
  }
  return false;
}

let scanned = 0, markers = 0, markerFiles = 0;
for (const { rel, abs } of scanSet) {
  let text;
  try { text = fs.readFileSync(abs, 'utf8'); }
  catch (e) { bad(rel, `cannot read file (${e.message})`); continue; }
  scanned++;
  const lines = text.split('\n');
  const found = []; // { off: the '#' offset, line }
  let off = 0;
  lines.forEach((line, i) => {
    if (MARKER_AT.test(line)) found.push({ off: off + line.indexOf('#'), line: i + 1 });
    off += line.length + 1;
  });
  markers += found.length;
  if (found.length) markerFiles++;

  const spansOf = res => { // { index, end } — Renovate's g-flag exec loop
    const out = [];
    for (const re of res) for (const m of text.matchAll(re)) out.push({ index: m.index, end: m.index + m[0].length });
    return out;
  };
  const matches = spansOf(matchers);
  let jsMatches; // lazily: only a miss needs them

  for (const mk of found) {
    const spanning = matches.filter(x => x.index <= mk.off && mk.off < x.end);
    const extracted = spanning.some(x =>
      !found.some(o => o !== mk && x.index <= o.off && o.off < x.end && o.off < mk.off)); // first marker in the span
    if (extracted) continue;
    jsMatches ??= spansOf(jsMatchers);
    let tail;
    if (spanning.length) tail = " — a second '# renovate:' marker above the same version: is swallowed as a comment line";
    else if (jsMatches.some(x => x.index <= mk.off && mk.off < x.end)) tail = ' — whitespace Renovate\'s regex engine does not recognize';
    else if (commentLinesReachVersion(lines, mk.line)) tail = " — comment lines do reach version: after it, so the marker's own syntax is at fault (datasource=… depName=…, single spaces, exact spelling)";
    else tail = ' — only comment lines may sit between the marker and version:';
    bad(rel, `line ${mk.line}: ${NOT_EXTRACTED}${tail}`, mk.line);
  }
  lines.forEach((line, i) => {
    if (!MARKER_AT.test(line) && NEAR.test(line)) bad(rel, `line ${i + 1}: marker-like comment Renovate will not see`, i + 1);
  });
}

if (STATUS === 0) {
  console.log('OK');
  console.log(`renovate markers: ${scanned} files scanned, ${markers} markers in ${markerFiles} files, all extracted`);
}
process.exit(STATUS);
NODE
