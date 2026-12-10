// Validate the actual Flutter projection of the served hub contract in CI.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { turnSchema } from "../src/planner.ts";

const frames: {
  kind: string;
  full: boolean;
  consent: boolean;
  turn: unknown;
}[] = JSON.parse(readFileSync(process.argv[2], "utf8"));
assert.ok(frames.length > 0, "Flutter emitted no model turns");
let sawDocument = false;
let sawNamedConfiguration = false;
for (const frame of frames) {
  const turn = turnSchema.parse(frame.turn);
  sawDocument ||= !!turn.contract?.operations.length;
  for (const target of turn.targets) {
    const fullDocument =
      !!target.configuration && "documents" in target.configuration;
    sawNamedConfiguration ||= !!target.name && fullDocument;
    if (!frame.consent || !target.included)
      assert.ok(!target.configuration && !target.name);
    if (!frame.full) assert.ok(!target.name && !fullDocument);
  }
}
assert.ok(sawNamedConfiguration, "No named lighting documents were exercised");
assert.ok(sawDocument, "No contract-driven model turns were exercised");
console.log(
  `Validated ${frames.length} Flutter projections of the live hub contract`,
);
