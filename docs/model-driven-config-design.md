# Model-Driven Config Interpretation Design

Captured 2026-12-23 from a design conversation about making the lighting model handle user config files directly instead of hardcoding every case in Rust.

## Goal

Users should be able to type a config file (e.g., "make my lights blue instead of off when I turn them off") and have the system just work — without building every single case into Rust. The bet is that software is going to zero: the model *is* the program.

## Architecture

- **Rust side becomes a thin driver.** It talks to the bulbs/devices. It does not parse config semantics.
- **The raw config file is handed to the model.** The model emits light commands (brightness, color, on/off state) directly.
- **Every new behavior is a prompt change, not a recompile.** No new match arms, no new enum variants, no redeploy for user preference changes.

## Making the model reliable (so it doesn't fuck up)

1. **Fine-tune on config-to-command pairs.** Generate a large dataset of config files mapped to valid light command outputs. Burn the mapping in rather than hoping the base model guesses it.
2. **Lock outputs to a strict schema.** Use JSON schema or function calling so the model physically cannot emit anything that isn't a valid light command. Invalid structure is impossible, not just unlikely.
3. **Validate in Rust before the wire.** A validator checks every emitted command against device specs (supported color ranges, brightness bounds, known light IDs). If it fails, feed the error back to the model as a retry prompt. This feedback loop is what turns occasional failures into near-zero.

## What this replaces

- The earlier idea of a separate config layer (JSON/TOML mapping off-states, parsed in Rust) was rejected — too much custom code per case.
- The idea of fine-tuning the model on per-user preferences as *training data* was also rejected for this path — users change behavior too easily and frequently; a config file is the right interface for that.
- Net result: one model, one forward pass. Config overrides and base lighting behavior both flow through the same path.

## Open questions

- How to version/migrate configs when the schema evolves.
- Whether the model should also handle multi-step sequences (e.g., "fade to blue over 10 seconds") or whether transitions stay in the Rust driver.
- Latency budget: model inference vs. direct command path for time-critical changes.
