#!/usr/bin/env node
// TypeScript runtime driver for scripts/differential_fuzz.rb.
//
//   node scripts/fuzz/drivers/node.mjs INPUTS_JSON [START_INDEX]
//   node scripts/fuzz/drivers/node.mjs --version
//
// Reads a JSON array of mutant strings, runs each through the released
// npm package's public API (parse(source).toText()), and writes one
// JSON result per line (flushed): accept (with the canonical text),
// reject (ParseError), or crash (any other exception).
//
// ASCIICHEM_TS_MODULE selects the module imported: default "asciichem"
// (the installed package, resolved from this file's location); an
// absolute path or file:// URL points at a built dist for local runs.

import { existsSync, readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const specifier = process.env.ASCIICHEM_TS_MODULE || "asciichem";

function moduleUrl(spec) {
  if (spec.startsWith("file://")) return spec;
  if (spec.startsWith("/") || spec.startsWith(".")) {
    return pathToFileURL(resolve(spec)).href;
  }
  return import.meta.resolve(spec);
}

const moduleFile = moduleUrl(specifier);
const asciichem = await import(moduleFile);
const { parse, ParseError } = asciichem;

function packageVersion() {
  let directory = dirname(fileURLToPath(moduleFile));
  for (;;) {
    const candidate = join(directory, "package.json");
    if (existsSync(candidate)) {
      try {
        const pkg = JSON.parse(readFileSync(candidate, "utf8"));
        if (pkg.name === "asciichem") return pkg.version;
      } catch {
        // keep walking up
      }
    }
    const parent = dirname(directory);
    if (parent === directory) return "unknown";
    directory = parent;
  }
}

if (process.argv[2] === "--version") {
  process.stdout.write(`asciichem ${packageVersion()}\n`);
  process.exit(0);
}

const inputsPath = process.argv[2];
if (!inputsPath) {
  process.stderr.write("usage: node.mjs INPUTS_JSON [START_INDEX]\n");
  process.exit(2);
}

const inputs = JSON.parse(readFileSync(inputsPath, "utf8"));
const start = process.argv[3] ? Number.parseInt(process.argv[3], 10) : 0;

for (let index = start; index < inputs.length; index += 1) {
  const source = inputs[index];
  let result;
  try {
    const text = parse(source).toText();
    result = { index, status: "accept", text };
  } catch (error) {
    if (error instanceof ParseError) {
      result = { index, status: "reject", error: String(error?.message ?? error) };
    } else {
      const name = error?.name ?? typeof error;
      const message = error?.message ?? String(error);
      result = { index, status: "crash", error: `${name}: ${message}` };
    }
  }
  process.stdout.write(`${JSON.stringify(result)}\n`);
}
