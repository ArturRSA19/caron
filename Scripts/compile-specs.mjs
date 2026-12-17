#!/usr/bin/env node
/**
 * Compiles TypeScript completion specs from withfig/autocomplete (MIT License)
 * into standalone ES2020 JavaScript modules executable inside Apple JavaScriptCore.
 *
 * Usage:
 *   node Scripts/compile-specs.mjs <withfig-src-dir> <output-dir> [spec1 spec2 ...]
 *
 * Example:
 *   node Scripts/compile-specs.mjs /tmp/withfig-autocomplete-src/src Sources/SpecEngine/Resources/Specs git npm cd ls
 */

import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { stripTypeScriptTypes } from "node:module";

const [, , srcDir, outDir, ...specNames] = process.argv;

if (!srcDir || !outDir) {
  console.error(
    "Usage: node Scripts/compile-specs.mjs <withfig-src-dir> <output-dir> [spec ...]"
  );
  process.exit(1);
}

const targets = specNames.length > 0 ? specNames : ["git", "npm", "cd", "ls"];
fs.mkdirSync(outDir, { recursive: true });

function transformImportsAndExports(jsCode) {
  let out = jsCode;

  // Replace imports from @fig/autocomplete-generators with runtime shim calls.
  out = out.replace(
    /import\s*\{([^}]+)\}\s*from\s*["']@fig\/autocomplete-generators["']\s*;?/g,
    (_, names) => {
      const cleaned = names
        .split(",")
        .map((n) => n.trim())
        .filter(Boolean)
        .map((n) => n.replace(/\s+as\s+/, ": "))
        .join(", ");
      return `const { ${cleaned} } = globalThis.__caronGenerators;`;
    }
  );

  // Replace imports from @fig/autocomplete-helpers if encountered in future specs.
  out = out.replace(
    /import\s*\{([^}]+)\}\s*from\s*["']@fig\/autocomplete-helpers["']\s*;?/g,
    (_, names) => {
      const cleaned = names
        .split(",")
        .map((n) => n.trim())
        .filter(Boolean)
        .map((n) => n.replace(/\s+as\s+/, ": "))
        .join(", ");
      return `const { ${cleaned} } = globalThis.__caronHelpers;`;
    }
  );

  // Strip `export ` modifiers from top-level declarations.
  out = out.replace(
    /^export\s+(const|let|var|function|async\s+function|class)\b/gm,
    "$1"
  );

  // Convert `export default <expr>;` into a return value captured by the IIFE.
  out = out.replace(
    /^export\s+default\s+([^;\n]+);?/gm,
    "return ($1);"
  );

  return out;
}

const header = `// Compiled from withfig/autocomplete (MIT License, Copyright (c) 2021 Hercules Labs Inc.)\n// Runtime target: Apple JavaScriptCore (local-only, no network access).\n`;

for (const name of targets) {
  const inputPath = path.join(srcDir, `${name}.ts`);
  if (!fs.existsSync(inputPath)) {
    console.error(`Spec source not found: ${inputPath}`);
    process.exit(1);
  }

  const tsSource = fs.readFileSync(inputPath, "utf8");
  const stripped = stripTypeScriptTypes(tsSource, {
    mode: "transform",
    sourceUrl: `${name}.ts`,
  });
  const body = transformImportsAndExports(stripped);

  const wrapped = `${header}(function () {\n"use strict";\n${body}\n})();\n`;

  // Validate syntax and verify it evaluates cleanly against the runtime shim.
  const sandbox = {
    globalThis: {},
    console: { log() {}, error() {}, warn() {} },
  };
  sandbox.globalThis = sandbox;
  sandbox.__caronGenerators = {
    filepaths: (options = {}) => ({ __caronBuiltin: "filepaths", options }),
    ai: () => ({ __caronBuiltin: "disabled" }),
    keyValue: () => ({ __caronBuiltin: "disabled" }),
    keyValueList: () => ({ __caronBuiltin: "disabled" }),
    valueList: () => ({ __caronBuiltin: "disabled" }),
  };
  sandbox.__caronHelpers = {};

  const result = vm.runInNewContext(wrapped, sandbox, {
    filename: `${name}.js`,
  });

  if (!result || (typeof result !== "object" && typeof result !== "function")) {
    console.error(`Failed to evaluate spec '${name}': unexpected default export.`);
    process.exit(1);
  }

  const resolvedSpec = typeof result === "function" ? result() : result;
  if (!resolvedSpec || !resolvedSpec.name) {
    console.error(`Spec '${name}' is missing required 'name' property.`);
    process.exit(1);
  }

  const outputPath = path.join(outDir, `${name}.js`);
  fs.writeFileSync(outputPath, wrapped, "utf8");
  const subCount = Array.isArray(resolvedSpec.subcommands)
    ? resolvedSpec.subcommands.length
    : 0;
  const optCount = Array.isArray(resolvedSpec.options)
    ? resolvedSpec.options.length
    : 0;
  console.log(
    `Compiled ${name}.ts -> ${outputPath} (${(wrapped.length / 1024).toFixed(1)} KiB, subcommands=${subCount}, options=${optCount})`
  );
}
