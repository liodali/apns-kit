const { after, describe, test } = require("node:test");
// The library is ESM; Node >= 22 supports require() of synchronous ESM modules.
const lib = require("../../src/index.js");
const { defineScenarios } = require("./scenarios.cjs");

defineScenarios(lib, { describe, test, after });
