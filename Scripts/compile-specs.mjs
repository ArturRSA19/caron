#!/usr/bin/env node
/**
 * Compiles TypeScript completion specs from withfig/autocomplete (MIT License)
 * into minified standalone ES2020 JavaScript modules executable inside Apple JavaScriptCore.
 *
 * By default (`--all`), packs all compiled specs into an indexed per-entry raw-deflate archive
 * (`caron-specs.pack` + `manifest.json`) for O(1) memory-mapped loading and compact bundle size.
 *
 * Usage:
 *   node Scripts/compile-specs.mjs <withfig-src-dir> <output-dir> [--all | spec1 spec2 ...] [--unpacked]
 *
 * Options:
 *   ESBUILD_NODE_MODULES  Optional path to node_modules containing esbuild, yaml, semver, strip-json-comments
 */

import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";
import zlib from "node:zlib";
import { createRequire } from "node:module";

const [, , srcDir, outDir, ...rawArgs] = process.argv;

if (!srcDir || !outDir) {
  console.error(
    "Usage: node Scripts/compile-specs.mjs <withfig-src-dir> <output-dir> [--all | spec ...] [--unpacked]"
  );
  process.exit(1);
}

const extraNodeModules =
  process.env.ESBUILD_NODE_MODULES || "/tmp/caron-spec-compiler/node_modules";

const require = createRequire(
  fs.existsSync(path.join(extraNodeModules, "esbuild", "package.json"))
    ? path.join(extraNodeModules, "esbuild", "package.json")
    : import.meta.url
);
const esbuild = require("esbuild");

// Proprietary / example specs explicitly excluded to preserve Caron's independent identity.
const EXCLUDED_TOP_LEVEL = new Set([
  "fig",
  "figterm",
  "cw",
  "q",
  "kiro",
  "example",
  "@fig",
  "@withfig",
]);

const unpacked = rawArgs.includes("--unpacked");
const requestedSpecs = rawArgs.filter((a) => !a.startsWith("--"));
const compileAll = requestedSpecs.length === 0 || rawArgs.includes("--all");

function walkTsFiles(dir, baseDir = dir) {
  const results = [];
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    const rel = path.relative(baseDir, full);
    const topSegment = rel.split(path.sep)[0].replace(/\.ts$/, "");
    if (EXCLUDED_TOP_LEVEL.has(topSegment)) continue;

    if (entry.isDirectory()) {
      results.push(...walkTsFiles(full, baseDir));
    } else if (entry.isFile() && entry.name.endsWith(".ts") && !entry.name.endsWith(".d.ts")) {
      results.push({ full, rel });
    }
  }
  return results;
}

function collectTargets() {
  const absSrc = path.resolve(srcDir);
  if (compileAll) {
    return walkTsFiles(absSrc);
  }
  const files = [];
  for (const name of requestedSpecs) {
    const direct = path.join(absSrc, `${name}.ts`);
    const indexed = path.join(absSrc, name, "index.ts");
    if (fs.existsSync(direct)) {
      files.push({ full: direct, rel: `${name}.ts` });
    } else if (fs.existsSync(indexed)) {
      files.push({ full: indexed, rel: path.join(name, "index.ts") });
    } else {
      console.error(`Spec source not found for '${name}'`);
      process.exit(1);
    }
  }
  return files;
}

const caronShimPlugin = {
  name: "caron-spec-shims",
  setup(build) {
    build.onResolve({ filter: /^@fig\/autocomplete-generators$/ }, () => ({
      path: "@fig/autocomplete-generators",
      namespace: "caron-shim",
    }));
    build.onResolve({ filter: /^@fig\/autocomplete-helpers$/ }, () => ({
      path: "@fig/autocomplete-helpers",
      namespace: "caron-shim",
    }));
    build.onResolve({ filter: /^typescript$/ }, () => ({
      path: "typescript",
      namespace: "caron-shim",
    }));
    build.onLoad({ filter: /.*/, namespace: "caron-shim" }, (args) => {
      if (args.path === "@fig/autocomplete-generators") {
        return {
          contents: `
            const g = globalThis.__caronGenerators;
            export const filepaths = g.filepaths;
            export const keyValue = g.keyValue;
            export const keyValueList = g.keyValueList;
            export const valueList = g.valueList;
            export const ai = g.ai;
          `,
          loader: "js",
        };
      }
      if (args.path === "@fig/autocomplete-helpers") {
        return {
          contents: `
            const h = globalThis.__caronHelpers;
            export const createVersionedSpec = h.createVersionedSpec;
          `,
          loader: "js",
        };
      }
      return { contents: "export default {};", loader: "js" };
    });
  },
};

function makeValidationSandbox() {
  const sandbox = {
    globalThis: null,
    console: { log() {}, error() {}, warn() {}, info() {} },
    __caronGenerators: {
      filepaths: (options = {}) => ({ __caronBuiltin: "filepaths", options }),
      keyValue: (options = {}) => ({ __caronBuiltin: "keyValue", options }),
      keyValueList: (options = {}) => ({ __caronBuiltin: "keyValueList", options }),
      valueList: (options = {}) => ({ __caronBuiltin: "valueList", options }),
      ai: () => ({ __caronBuiltin: "disabled" }),
    },
    __caronHelpers: {
      createVersionedSpec: (specName, versions) => ({
        __caronVersionedSpec: true,
        name: specName,
        versions: Array.isArray(versions) ? versions : [],
      }),
    },
    __caronLoadSpec: () => null,
  };
  sandbox.globalThis = sandbox;
  return sandbox;
}

async function main() {
  const absOut = path.resolve(outDir);
  if (compileAll && fs.existsSync(absOut)) {
    fs.rmSync(absOut, { recursive: true, force: true });
  }
  fs.mkdirSync(absOut, { recursive: true });

  const targets = collectTargets();
  const manifestEntries = new Map();
  const aliasMap = {};
  const compiledMap = new Map();

  let skippedCount = 0;
  let totalRawBytes = 0;
  const failures = [];

  const BATCH_SIZE = 24;

  for (let i = 0; i < targets.length; i += BATCH_SIZE) {
    const batch = targets.slice(i, i + BATCH_SIZE);
    await Promise.all(
      batch.map(async ({ full, rel }) => {
        const normalizedRel = rel.split(path.sep).join("/");
        const outRel = normalizedRel.endsWith("/index.ts")
          ? normalizedRel.slice(0, -"/index.ts".length) + ".js"
          : normalizedRel.slice(0, -".ts".length) + ".js";
        const specId = outRel.slice(0, -".js".length);
        const isTopLevel = !specId.includes("/");

        try {
          const buildRes = await esbuild.build({
            entryPoints: [full],
            bundle: true,
            minify: true,
            write: false,
            format: "iife",
            globalName: "__caronSpecMod",
            target: ["es2020", "safari15"],
            platform: "neutral",
            mainFields: ["module", "main"],
            nodePaths: [extraNodeModules],
            plugins: [caronShimPlugin],
            logLevel: "silent",
          });

          const rawCode = buildRes.outputFiles[0].text;
          const wrapped =
            `(function(){"use strict";${rawCode}` +
            `return __caronSpecMod&&__caronSpecMod.default!==undefined?__caronSpecMod.default:__caronSpecMod;})();\n`;

          const sandbox = makeValidationSandbox();
          const evaluated = vm.runInNewContext(wrapped, sandbox, {
            filename: outRel,
            timeout: 1000,
          });

          if (!evaluated || (typeof evaluated !== "object" && typeof evaluated !== "function")) {
            skippedCount++;
            return;
          }

          let resolved = evaluated;
          if (typeof evaluated === "function") {
            try {
              resolved = evaluated();
            } catch {
              resolved = { name: path.basename(specId) };
            }
          }

          if (
            !isTopLevel &&
            resolved &&
            typeof resolved === "object" &&
            !resolved.name &&
            !resolved.subcommands &&
            !resolved.options &&
            !resolved.args &&
            !resolved.__caronVersionedSpec
          ) {
            skippedCount++;
            return;
          }

          const rawBuf = Buffer.from(wrapped, "utf8");
          compiledMap.set(specId, { outRel, rawBuf });
          totalRawBytes += rawBuf.length;

          if (isTopLevel) {
            const desc =
              typeof resolved?.description === "string"
                ? resolved.description.trim()
                : "";
            const names = Array.isArray(resolved?.name)
              ? resolved.name.filter((n) => typeof n === "string" && n.length > 0)
              : typeof resolved?.name === "string" && resolved.name.length > 0
                ? [resolved.name]
                : [specId];

            const primaryName = specId;
            manifestEntries.set(primaryName, {
              name: primaryName,
              description: desc,
              aliases: names.filter((n) => n !== primaryName),
            });

            for (const alias of names) {
              if (alias !== primaryName && !EXCLUDED_TOP_LEVEL.has(alias)) {
                aliasMap[alias] = primaryName;
              }
            }
          }
        } catch (err) {
          failures.push({ rel, message: err?.message || String(err) });
        }
      })
    );
  }

  const sortedIds = Array.from(compiledMap.keys()).sort();
  const packEntries = {};
  let totalPackBytes = 0;

  if (unpacked) {
    for (const id of sortedIds) {
      const { outRel, rawBuf } = compiledMap.get(id);
      const outPath = path.join(absOut, outRel);
      fs.mkdirSync(path.dirname(outPath), { recursive: true });
      fs.writeFileSync(outPath, rawBuf);
    }
  } else {
    const chunks = [];
    let offset = 0;
    for (const id of sortedIds) {
      const { rawBuf } = compiledMap.get(id);
      const compressed = zlib.deflateRawSync(rawBuf, { level: 9 });
      packEntries[id] = [offset, compressed.length, rawBuf.length];
      chunks.push(compressed);
      offset += compressed.length;
    }
    const packBuffer = Buffer.concat(chunks);
    totalPackBytes = packBuffer.length;
    fs.writeFileSync(path.join(absOut, "caron-specs.pack"), packBuffer);
  }

  const commands = Array.from(manifestEntries.values()).sort((a, b) =>
    a.name.localeCompare(b.name)
  );
  const manifest = {
    version: 2,
    source: "withfig/autocomplete",
    license: "MIT",
    specCount: sortedIds.length,
    commandCount: commands.length,
    commands,
    aliases: Object.fromEntries(
      Object.entries(aliasMap).sort(([a], [b]) => a.localeCompare(b))
    ),
    entries: packEntries,
  };

  fs.writeFileSync(
    path.join(absOut, "manifest.json"),
    JSON.stringify(manifest),
    "utf8"
  );

  console.log(
    `Compiled ${sortedIds.length} specs (${commands.length} top-level commands, ${Object.keys(aliasMap).length} aliases), skipped ${skippedCount}, ${failures.length} failures. Raw: ${(totalRawBytes / 1048576).toFixed(2)} MiB` +
      (unpacked ? " (unpacked)" : `, Packed: ${(totalPackBytes / 1048576).toFixed(2)} MiB`)
  );
  if (failures.length > 0) {
    for (const f of failures.slice(0, 15)) {
      console.log(`  - ${f.rel}: ${f.message.split("\n")[0]}`);
    }
    process.exitCode = 1;
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
