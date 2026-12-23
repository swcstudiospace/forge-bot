# Core protocol, version 1

How the host and one core process talk. The design is in [SPEC.md](SPEC.md) section 4; this page is what Phase 4 built.

## Frames

A frame is a 4-byte big-endian length and then that many bytes of payload, on the core's standard input and output (Erlang's `packet: 4`). A payload is at most 1,048,576 bytes, either way.

## Envelope

A payload is one JSON object with exactly these five fields, in any order:

| Field | Value |
|---|---|
| `v` | `1` |
| `seq` | A whole number from 0 to 2^64 - 1, without a sign, a point or an exponent |
| `type` | A string, written without a backslash |
| `run_id` | A string of at most 128 bytes as written |
| `body` | An object |

The five names are written without a backslash, and none is repeated.

## What the core answers

| It reads | It answers | Then |
|---|---|---|
| `echo` | The same payload, byte for byte | Goes on |
| Any other `type` | `error` with `unknown_type` and the frame's `run_id` | Goes on |
| A payload that is not JSON | `error` with `invalid_json` | Goes on |
| JSON that is not an envelope | `error` with `invalid_envelope` | Goes on |
| Another `v`, in any frame | `error` with `unsupported_version` | Exits 4 |
| A length over the limit | `error` with `frame_too_large` | Exits 3 |

An `error` frame has the body `{"reason": "..."}`. Its `seq` counts the frames that the core wrote itself, from 0. Its `run_id` is empty where the frame's could not be read.

## Exit statuses

| Status | Meaning |
|---|---|
| 0 | The input ended between frames |
| 2 | The input ended inside a frame, or could not be read |
| 3 | A frame's length was over the limit |
| 4 | The frame was for another protocol version |
| 5 | The answer could not be written |

## JSON

The parser reads RFC 8259 JSON. It refuses more than that standard in two ways: arrays and objects nest at most 64 deep, and a string holds only valid UTF-8 and whole surrogate pairs.

## What is proved

The crate in `core/protocol` (parser, envelope and answers) is `#![total]`. Building it proves that no function in it panics and that each one ends, for every input. The proof does not cover:

- running out of memory. The input is at most 1 MiB, and the parser does not recurse;
- the frame loop in `core/main`, which does IO and is not total;
- whether the answers are the right ones. Tests check that, not proofs;
- what Rattle's own proofs do not cover ([its threat model](https://github.com/anthropics/rattle/blob/3237c1496bb7566637d2bacf51c67d8c984d4e56/rattle/docs/THREAT_MODEL.md)).
