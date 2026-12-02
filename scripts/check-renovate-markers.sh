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
#      line), and that match spans no whitespace outside RE2's \s — Renovate
#      runs the regex under RE2, whose \s is ASCII-only; Node's is not. The
#      message names the cause: a second marker, exotic whitespace, the marker's
#      own syntax (comment lines do reach version: after it), or a non-comment
#      line in between.
#   4. No marker-like comment — "# renov<word>: datasource=" / "depName="
#      anywhere on a line — escapes rule 3: a misspelt, capitalised or trailing
#      (after version:) marker is a Renovate non-match this check must still see.
#
# A marker Renovate cannot see fails silently (#394: a "# serge:" line between
# the marker and version: stopped 23 spec.version bumps; fixed by #409): the
# bump degrades to image-only and the catalog keeps the old version.
#
# Needs node on PATH (nix-shell shell.nix). With no arguments, scans every repo
# file matched by managerFilePatterns (skipping .git/ and node_modules/; a plain
# walk — gitignored scratch trees are not excluded, so run it on a clean checkout);
# with explicit paths, checks exactly those
# (relative to the caller's directory; rule 2's floor is a property of the tree
# and is skipped). Failures are GitHub annotations, ::error file=<path>[,line=<n>]
# on stderr; exit 0 = every marker extracted.
set -euo pipefail

INVOKE_DIR="$PWD"
cd "$(dirname "$0")/.."
command -v node >/dev/null || { echo "::error::node is required (nix-shell shell.nix provides it)" >&2; exit 1; }

INVOKE_DIR="$INVOKE_DIR" node - "$@" <<'NODE'
'use strict';
const fs = require('fs');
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
    return JSON.parse('"' + lit.slice(1, -1).replace(/"/g, '\\"') + '"');
  } catch (e) { failConfig(`cannot decode a string literal near ${lit.slice(0, 40)}…: ${e.message}`); }
}
function arrayStrings(objText, key) { // the string elements of `key: [ … ]` (quoted or bare key) inside one object's text
  const m = new RegExp("\\b[\"']?" + key + "[\"']?\\s*:\\s*\\[").exec(objText);
  if (!m) return null;
  let i = m.index + m[0].length, depth = 1;
  const out = [];
  while (i < objText.length && depth > 0) {
    const c = objText[i], d = objText[i + 1];
    if (c === '"' || c === "'") { const j = endOfString(objText, i); out.push(decodeString(objText.slice(i, j + 1))); i = j + 1; continue; }
    if (c === '/' && d === '/') { while (i < objText.length && objText[i] !== '\n') i++; continue; }
    if (c === '/' && d === '*') { i = objText.indexOf('*/', i + 2); if (i < 0) break; i += 2; continue; }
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
const matchers = matchStrings.map(s => {
  try { return new RegExp(s, 'g'); }
  catch (e) { failConfig(`matchStrings entry does not compile: ${e.message}`); }
});

// --- scan set ----------------------------------------------------------------
const args = process.argv.slice(2);
function walk(dir) {
  const out = [];
  for (const ent of fs.readdirSync(path.join(ROOT, dir), { withFileTypes: true })) {
    if (ent.name === '.git' || ent.name === 'node_modules') continue;
    const rel = dir ? `${dir}/${ent.name}` : ent.name;
    if (ent.isDirectory()) out.push(...walk(rel));
    else if (ent.isFile()) out.push(rel);
  }
  return out;
}
let STATUS = 0;
let scanSet;
if (args.length > 0) {
  scanSet = args.map(a => {
    const abs = path.resolve(INVOKE_DIR, a);
    const rel = path.relative(ROOT, abs).split(path.sep).join('/');
    const inside = rel !== '' && !rel.startsWith('../') && rel !== '..' && !path.isAbsolute(rel);
    return { rel: inside ? rel : abs, abs };
  });
} else {
  const all = walk('');
  scanSet = all.filter(f => predicates.some(p => p.re.test(f))).map(f => ({ rel: f, abs: path.join(ROOT, f) }));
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
const NEAR = /#[ \t]*renov\w*[ \t]*:[ \t]*(datasource|depName)[ \t]*=/i; // unanchored: anywhere on the line
// Whitespace JS \s matches and RE2 \s does not. Built from a string with doubled
// backslashes, never a regex literal: a \u escape inside a literal is easily
// turned into the literal character by editors and tooling, and U+2028/U+2029
// end a regex literal.
const NON_RE2_WS = new RegExp("[\\u000b\\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000\\ufeff]");
const NOT_EXTRACTED = "'# renovate:' marker is not extracted by renovate.json5 matchStrings";
const bad = (rel, msg, line) => { console.error(`::error file=${rel}${line ? `,line=${line}` : ''}::${rel}: ${msg}`); STATUS = 1; };
// Do the lines after a marker reach version: through comment/blank lines only?
// Then the marker's own text is what broke the match, not what follows it.
function commentLinesReachVersion(lines, after) {
  for (let i = after; i < lines.length; i++) {
    if (lines[i] === '' || /^[ \t]*#/.test(lines[i])) continue;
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

  const matches = []; // { index, end, text } — Renovate's g-flag exec loop
  for (const re of matchers) for (const m of text.matchAll(re)) matches.push({ index: m.index, end: m.index + m[0].length, text: m[0] });

  for (const mk of found) {
    const spanning = matches.filter(x => x.index <= mk.off && mk.off < x.end);
    const extracted = spanning.some(x =>
      !NON_RE2_WS.test(x.text) &&
      !found.some(o => o !== mk && x.index <= o.off && o.off < x.end && o.off < mk.off)); // first marker in the span
    if (extracted) continue;
    let tail;
    if (spanning.length && spanning.every(x => NON_RE2_WS.test(x.text))) tail = ' — whitespace Renovate\'s regex engine does not recognize';
    else if (spanning.length) tail = " — a second '# renovate:' marker above the same version: is swallowed as a comment line";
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
