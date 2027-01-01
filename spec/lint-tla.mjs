#!/usr/bin/env node
import { readdirSync, readFileSync, existsSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const SPEC_DIR = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(SPEC_DIR, '..');

const SPEC_RE = /^SPECIFICATION\s+(\S+)/;
const SYMMETRY_RE = /^SYMMETRY\b/;
const CONSTRAINT_RE = /^CONSTRAINT\b/;
const SECTION_RE = /^(INVARIANTS?|PROPERTIES|CONSTANTS|INIT|NEXT)\b/;
const IDENT_RE = /^[A-Za-z_]\w*$/;
const REFINEMENT_RE = /REFINEMENT\s+MAPPING/;
const TYPE_OK_RE = /\bTypeOK\s*==|\bTypeInv\s*==/;
const WF_RE = /\bWF_/;
const SF_RE = /\bSF_/;
const BROKEN_CLONE_RE = /\b\w+(?:Broken|Unfixed|Buggy)\s*==/;
const TEMPORAL_OP_RE = /(~>|<>|\[\])/;
const NON_PROP_OPS_RE = /^(Spec|SpecWithJitterFairness|Next|Fairness|FairnessWithJitter)$/;
const OP_BLOCK_RE = /^([A-Za-z_]\w*)\s*==[\s\S]*?(?=^[A-Za-z_]\w*\s*==|^====)/gm;

function stripTlaComments(src) {
  let out = src.replace(/\(\*[\s\S]*?\*\)/g, (m) => m.replace(/[^\n]/g, ' '));
  out = out.replace(/\\\*.*$/gm, '');
  return out;
}

function parseCfgDirective(line, state) {
  const specMatch = SPEC_RE.exec(line);
  if (specMatch) {
    state.specName = specMatch[1];
    state.section = '';
    return true;
  }
  if (SYMMETRY_RE.test(line)) {
    state.hasSymmetry = true;
    state.section = '';
    return true;
  }
  if (CONSTRAINT_RE.test(line)) {
    state.hasConstraint = true;
    state.section = '';
    return true;
  }
  const secMatch = SECTION_RE.exec(line);
  if (secMatch) {
    state.section = secMatch[1].replace(/S$/, '');
    return true;
  }
  return false;
}

function parseCfg(cfgText) {
  const state = {
    invariants: [],
    properties: [],
    section: '',
    specName: '',
    hasSymmetry: false,
    hasConstraint: false
  };
  for (const rawLine of cfgText.split(/\r?\n/)) {
    const line = rawLine.replace(/\\\*.*$/, '').trim();
    if (!line || parseCfgDirective(line, state)) continue;
    const token = line.split(/\s+/)[0];
    if (!IDENT_RE.test(token)) continue;
    if (state.section === 'INVARIANT') state.invariants.push(token);
    else if (state.section === 'PROPERTIE' || state.section === 'PROPERTY') state.properties.push(token);
  }
  return {
    specName: state.specName,
    invariants: state.invariants,
    properties: state.properties,
    hasSymmetry: state.hasSymmetry,
    hasConstraint: state.hasConstraint
  };
}

function findMatchingCfgs(stem, cfgFiles) {
  return cfgFiles.filter((c) => {
    if (c === `${stem}.cfg` || c === `${stem}Escalated.cfg`) return true;
    return stem === 'CrossProcessLockingAndLogs' && c.startsWith('CrossProcessLocking');
  });
}

function checkTlaSpecRules(tlaName, raw, code, errors, warnings) {
  if (!REFINEMENT_RE.test(raw)) {
    errors.push(`${tlaName}: missing REFINEMENT MAPPING block`);
  }
  if (!TYPE_OK_RE.test(code)) {
    errors.push(`${tlaName}: missing TypeOK/TypeInv operator`);
  }
  if (!WF_RE.test(code)) {
    errors.push(`${tlaName}: missing WF_ fairness constraint`);
  }
  if (BROKEN_CLONE_RE.test(code)) {
    errors.push(`${tlaName}: forbidden *Broken/*Unfixed/*Buggy action clone detected`);
  }
  if (SF_RE.test(code)) {
    warnings.push(`${tlaName}: uses SF_ strong fairness (verify refinement justification)`);
  }
}

function checkCfgSet(matchingCfgs, errors, warnings) {
  const allInvariants = new Set();
  const allProperties = new Set();
  for (const cfgName of matchingCfgs) {
    const cfgPath = join(SPEC_DIR, cfgName);
    if (!existsSync(cfgPath)) continue;
    const parsed = parseCfg(readFileSync(cfgPath, 'utf8'));
    if (!parsed.specName) {
      errors.push(`${cfgName}: missing SPECIFICATION directive`);
    }
    if (parsed.hasSymmetry && parsed.properties.length > 0) {
      errors.push(`${cfgName}: SYMMETRY combined with temporal PROPERTIES`);
    }
    if (parsed.hasConstraint) {
      warnings.push(`${cfgName}: uses CONSTRAINT (verify failing states are not pruned)`);
    }
    for (const inv of parsed.invariants) allInvariants.add(inv);
    for (const prop of parsed.properties) allProperties.add(prop);
  }
  return { allInvariants, allProperties };
}

function checkTemporalWiring(tlaName, code, allProperties, errors) {
  for (const m of code.matchAll(OP_BLOCK_RE)) {
    const opName = m[1];
    if (TEMPORAL_OP_RE.test(m[0]) && !NON_PROP_OPS_RE.test(opName) && !allProperties.has(opName)) {
      errors.push(`${tlaName}: temporal property ${opName} is not enabled in any matching .cfg`);
    }
  }
}

function lintSpecFile(tlaName, cfgFiles, errors, warnings) {
  const stem = tlaName.replace(/\.tla$/, '');
  const raw = readFileSync(join(SPEC_DIR, tlaName), 'utf8');
  const code = stripTlaComments(raw);
  checkTlaSpecRules(tlaName, raw, code, errors, warnings);

  const matchingCfgs = findMatchingCfgs(stem, cfgFiles);
  if (matchingCfgs.length === 0) {
    errors.push(`${tlaName}: no matching .cfg file found`);
    return;
  }

  const { allInvariants, allProperties } = checkCfgSet(matchingCfgs, errors, warnings);
  if (!allInvariants.has('TypeOK') && !allInvariants.has('TypeInv')) {
    errors.push(`${tlaName}: TypeOK/TypeInv not enabled in any .cfg`);
  }
  checkTemporalWiring(tlaName, code, allProperties, errors);
}

function main() {
  const tlaFiles = readdirSync(SPEC_DIR)
    .filter((f) => f.endsWith('.tla'))
    .sort((a, b) => a.localeCompare(b));
  const cfgFiles = readdirSync(SPEC_DIR)
    .filter((f) => f.endsWith('.cfg'))
    .sort((a, b) => a.localeCompare(b));

  const errors = [];
  const warnings = [];
  for (const tlaName of tlaFiles) {
    lintSpecFile(tlaName, cfgFiles, errors, warnings);
  }

  for (const w of warnings) {
    console.log(`  WARN  [LINT] ${w}`);
  }
  for (const e of errors) {
    console.error(`  FAIL  [LINT] ${e}`);
  }
  if (errors.length === 0) {
    console.log(`  PASS  [LINT] ${tlaFiles.length}/${tlaFiles.length} TLA+ specs clean across ${cfgFiles.length} .cfg files (0 errors, ${warnings.length} warning(s))`);
    process.exit(0);
  }
  console.error(`TLA+ lint failed: ${errors.length} error(s), ${warnings.length} warning(s) in ${REPO_ROOT}`);
  process.exit(1);
}

main();
