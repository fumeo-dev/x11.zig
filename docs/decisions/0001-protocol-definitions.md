# ADR 0001: Protocol definition strategy

- Status: Accepted; restricted generator prototype implemented.
- Issue: [#40](https://github.com/fumeo-dev/x11.zig/issues/40)
- Date: 2026-12-20

## Context

The current core protocol surface is deliberately small and handwritten.
Each request declaration currently combines public request fields, wire
encoding, reply decoding, and response metadata. This is understandable at
the current scale, but manually maintaining the full core protocol and useful
extensions would duplicate mechanical XML-defined layouts and make broad
coverage expensive to review.

The project also needs to preserve its existing Zig-native API, flat
`protocol.xproto` namespace, request-owned packet encoding, and compile-time
request validation. A generator must not become a runtime dependency, impose
reflection on every request, or make normal builds depend on network access.

## Decision

Use a **hybrid protocol-definition model**:

1. The XML protocol descriptions maintained by the XCB protocol project are
   the machine-readable source for mechanical wire definitions. Pin the exact
   upstream revision used for each regeneration; do not track a moving branch.
2. Generate Zig declarations for mechanical protocol data: numeric
   identifiers, enums, masks, fixed-layout structures, request/reply/event
   wire fields, and their straightforward encoding/decoding.
3. Check generated Zig source into the repository. Consumers build the
   checked-in source and do not need the XML files, Python, or network access.
4. Keep ergonomic public request/event APIs and behavior that requires
   project-specific policy handwritten. This includes ownership decisions,
   `Client`/`Inbox` lifecycle behavior, response specialization, convenience
   defaults, and deliberate restrictions or safer interfaces.
5. Continue exporting the public core surface through the flat
   `protocol.xproto` namespace. Generated implementation modules are not
   themselves a commitment to expose generator-shaped public APIs.
6. Keep the generator deterministic and offline. The initial prototype should
   use Python 3's standard library only, with no third-party packages; it is a
   maintainer tool, not part of the library build.

## Consequences

### Benefits

- Mechanical wire layouts can be checked against a versioned protocol source.
- Generated code is reviewable in ordinary Zig diffs and remains usable by
  consumers without generation tooling.
- Handwritten APIs can remain idiomatic and stable even when XML naming or
  representation is awkward.
- The project can add protocol coverage incrementally without requiring a
  runtime codec framework.

### Costs and constraints

- The repository must retain the pinned XML source or a reproducible way to
  obtain that exact revision for regeneration. Regeneration must never fetch
  an unpinned latest version.
- Generator output and handwritten wrappers create a boundary that needs
  clear ownership: generated code owns mechanical wire layout; handwritten
  code owns API ergonomics and policy.
- The generator must explicitly reject or defer XML constructs it does not
  understand. It must not silently emit incomplete or guessed wire layouts.
- Generated files increase repository size and require review of both source
  XML changes and resulting Zig diffs.
- Complex X11 constructs may need handwritten adapters. The generator is not
  required to translate every XML construct in its first version.

## Alternatives considered

### Continue hand-writing every declaration

This keeps the current implementation straightforward and avoids a generator.
It is reasonable for a small protocol subset, but does not scale well to broad
core and extension coverage. It also leaves wire-layout transcription as a
repeated source of mistakes. Handwritten declarations remain appropriate for
ergonomic wrappers and protocol constructs not yet supported by the generator.

### Expose generated declarations directly as the entire public API

This maximizes mechanical coverage but couples the public API to XML naming,
wire-oriented representations, and generator limitations. It conflicts with
the project's goal of an idiomatic Zig interface and would make later API
refinement harder.

### Runtime reflection or a generic wire-codec framework

This adds runtime indirection and a broad abstraction to solve a source
maintenance problem. The project already uses compile-time request contracts
and request-owned encoders. A generated source layer addresses duplication
without changing that runtime model.

## Prototype and acceptance plan

The strategy is accepted. The restricted prototype in `tools/protocolgen`
demonstrates the generator boundary for a representative core protocol slice.
It intentionally does not attempt broad protocol coverage; unsupported XML
constructs fail explicitly. Its scope and regeneration workflow are documented
in `tools/protocolgen/README.md`.

The prototype's checked-in output demonstrates:

- pin and record an exact upstream XML revision and license/provenance;
- generate checked-in Zig for at least one request/reply pair and one event;
- cover at least one variable-length field or list, including length and
  padding rules;
- compare generated wire bytes and decoded values against protocol fixtures
  in both byte orders where applicable;
- produce byte-for-byte stable output on repeated runs;
- fail clearly on an unsupported construct rather than guessing;
- leave the existing handwritten public API and `protocol.xproto` exports
  intact while demonstrating how a handwritten declaration can wrap or
  re-export generated mechanics.

The input is a wire-definition excerpt from upstream `src/xproto.xml` at
xcbproto commit `c70aba5cc6ae87757111dac737fc814b3605f0d4` (upstream Git blob
`15476afa55072c317af129f37e2617d80805630f`). The excerpt retains the original
XML copyright/license notice, and the upstream `COPYING` file is vendored at
`tools/protocolgen/vendor/COPYING` (blob
`54bfbe5b02074d0c276959c9140072ccba0dc670`). The pinned input is checked in,
so generation and tests are offline.

The generated `QueryTree` request/reply covers its fixed request, 32-byte
reply prefix, and counted `WINDOW` list; generated `Expose` covers the fixed
event packet. Their request/reply/event fixtures exercise both byte orders.
`QueryTree` is re-exported through the flat public `protocol.xproto` namespace;
its wire encoder and decoder remain in the checked-in generated module.
The generator is a Python 3 standard-library maintainer tool. It writes
`src/protocol/generated/xproto.zig`, which is included in test discovery.
The generated module imports the dependency-neutral `protocol/request.zig`
contract module, while `protocol.zig` re-exports the same public
`ResponseKind` and `validateRequest()` declarations. This avoids an import
cycle when the generated request is exposed through `protocol.xproto`.
CI checks deterministic output and rejects unsupported constructs.

The extension request contract and BIG-REQUESTS boundary are defined in
[ADR 0002](0002-extension-protocol.md). The generator must preserve that
separation: core requests retain their static opcode and encoder contract,
while extension declarations receive the negotiated major opcode at encoding
time. Coordinate #39 (the value-list encoder) with this generated declaration
model rather than introducing a competing protocol-description abstraction.
