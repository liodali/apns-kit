import { after, describe, test } from "node:test";
import * as lib from "../../src/index.js";
import scenarios from "./scenarios.cjs";

scenarios.defineScenarios(lib, { describe, test, after });
