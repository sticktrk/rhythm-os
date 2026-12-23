# LLM-Driven Config Interpretation for Lighting Control

Design note from conversation, 2026-12-23.

## Goal

Users should be able to type a config file, have the model interpret it, and set the lights — without building every case into Rust. The model is the program; Rust is just the device driver.

## Architecture

1. **Raw config in, model interprets.** Do not parse the config file in Rust. Hand the raw file contents to the model and let it emit light commands. Every new behavior is a prompt change, not a recompile.
2. **Rust is the driver.** The Rust binary talks to the bulbs. It does not contain business logic for lighting behavior.

## Making the model reliable

1. **Fine-tune on config-to-command pairs.** Build a large dataset of config files mapped to valid light commands so the mapping is learned, not guessed.
2. **Strict output schema.** Constrain outputs with JSON schema or function calling so the model physically cannot emit anything that isn't a valid light command.
3. **Validate in Rust, retry on failure.** A Rust-side validator checks every command against device specs before it hits the wire. On failure, feed the error back to the model for a retry. This loop turns occasional failures into near-zero error rates.

## Related repos

- rhythm-os (this repo) — Rust server
- rhythm-home-assistant — Home Assistant packaging + admin UI
- rhythm-os-addon — HA add-on
