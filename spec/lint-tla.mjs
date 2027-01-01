#!/usr/bin/env node
import { readdirSync, readFileSync, existsSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const SPEC_DIR = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(SPEC_DIR, '..');

function stripTlaComments(src) {
  let out = src.replace(/\(\*[\s\S]*?\*\)/g, (m) => m.replace(/[^\n]/g, ' '));
  out = out.replace(/\\\*.*$/gm, '');
  return out;
}

function parseCfg(cfgText) {
  const invariants = [];
  const properties = [];
  let section = '';
  let specName = '';
  let hasSymmetry = false;
  let hasConstraint = false;
  for (const rawLine of cfgText.split(/\r?\n/)) {
    const line = rawLine.replace(/\\\*.*$/, '').trim();
    if (!line) continue;
    if (/^SPECIFICATION\s+(\S+)/.test(line)) {
      specName = RegExp.$1;
      section = '';
      continue;
    }
    if (/^SYMMETRY\b/.test(line)) {
      hasSymmetry = true;
      section = '';
      continue;
    }
    if (/^CONSTRAINT\b/.test(line)) {
      hasConstraint = true;
      section = '';
      continue;
    }
    if (/^(INVARIANTS?|PROPERTIES|CONSTANTS|INIT|NEXT)\b/.test(line)) {
      section = RegExp.$1.replace(/S$/, '');
      continue;
    }
    const token = line.split(/\s+/)[0];
    if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(token)) continue;
    if (section === 'INVARIANT') invariants.push(token);
    else if (section === 'PROPERTIE' || section === 'PROPERTY') properties.push(token);
  }
  return { specName, invariants, properties, hasSymmetry, hasConstraint };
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
  let checked = 0;

  for (const tlaName of tlaFiles) {
    const stem = tlaName.replace(/\.tla$/, '');
    const tlaPath = join(SPEC_DIR, tlaName);
    const raw = readFileSync(tlaPath, 'utf8');
    const code = stripTlaComments(raw);
    checked++;

    if (!/REFINEMENT\s+MAPPING/.test(raw)) {
      errors.push(`${tlaName}: missing REFINEMENT MAPPING block`);
    }
    if (!/\bTypeOK\s*==|\bTypeInv\s*==/.test(code)) {
      errors.push(`${tlaName}: missing TypeOK/TypeInv operator`);
    }
    if (!/\bWF_/.test(code)) {
      errors.push(`${tlaName}: missing WF_ fairness constraint`);
    }
    if (/\b[A-Za-z0-9_]+(?:Broken|Unfixed|Buggy)\s*==/.test(code)) {
      errors.push(`${tlaName}: forbidden *Broken/*Unfixed/*Buggy action clone detected`);
    }
    if (/\bSF_/.test(code)) {
      warnings.push(`${tlaName}: uses SF_ strong fairness (verify refinement justification)`);
    }

    const matchingCfgs = cfgFiles.filter((c) => {
      if (c === `${stem}.cfg` || c === `${stem}Escalated.cfg`) return true;
      if (stem === 'CrossProcessLockingAndLogs' && c.startsWith('CrossProcessLocking')) return true;
      return false;
    });
    if (matchingCfgs.length === 0) {
      errors.push(`${tlaName}: no matching .cfg file found`);
      continue;
    }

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

    if (!allInvariants.has('TypeOK') && !allInvariants.has('TypeInv')) {
      errors.push(`${tlaName}: TypeOK/TypeInv not enabled in any .cfg`);
    }

    const temporalOps = [];
    for (const m of code.matchAll(/^([A-Za-z_][A-Za-z0-9_]*)\s*==[\s\S]*?(?=^[A-Za-z_][A-Za-z0-9_]*\s*==|^====)/gm)) {
      const opName = m[1];
      const body = m[0];
      if (/(~>|<>|\[\])/.test(body) && !/^(Spec|SpecWithJitterFairness|Next|Fairness|FairnessWithJitter)$/.test(opName)) {
        temporalOps.push(opName);
      }
    }
    for (const opName of temporalOps) {
      if (!allProperties.has(opName)) {
        errors.push(`${tlaName}: temporal property ${opName} is not enabled in any matching .cfg`);
      }
    }
  }

  for (const w of warnings) {
    console.log(`  WARN  [LINT] ${w}`);
  }
  for (const e of errors) {
    console.error(`  FAIL  [LINT] ${e}`);
  }
  if (errors.length === 0) {
    console.log(`  PASS  [LINT] ${checked}/${tlaFiles.length} TLA+ specs clean across ${cfgFiles.length} .cfg files (0 errors, ${warnings.length} warning(s))`);
    process.exit(0);
  }
  console.error(`TLA+ lint failed: ${errors.length} error(s), ${warnings.length} warning(s) in ${REPO_ROOT}`);
  process.exit(1);
}

main();
