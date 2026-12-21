# Protocol generator prototype

This is a maintainer-only, offline prototype for the hybrid protocol-definition
model in [ADR 0001](../../docs/decisions/0001-protocol-definitions.md). Its Python
code uses only the standard library, and it uses the project's pinned Zig 0.17.1
formatter to canonicalize generated source. Normal library builds consume
checked-in Zig and do not run Python or fetch protocol sources.

## Pinned source and provenance

The input is an excerpt of `src/xproto.xml` from the freedesktop XCB protocol
repository, mirrored at
<https://github.com/gitlab-freedesktop-mirrors/xcbproto>.

- Upstream commit: `c70aba5cc6ae87757111dac737fc814b3605f0d4`
- Upstream file: `src/xproto.xml`
- Upstream Git blob ID: `15476afa55072c317af129f37e2617d80805630f`
- Vendored excerpt SHA-256: `3c67c6f105310a003876a7ac997b60e255a62aa8844c85e00dc30af7397ad95e`
- Upstream license file: `COPYING` (Git blob `54bfbe5b02074d0c276959c9140072ccba0dc670`)
- Original wire-declaration copyright and license notice are retained in the
  XML excerpt; the upstream `COPYING` file is included alongside it.

`vendor/xproto.xml` contains the `WINDOW` XID declaration, the `QueryTree`
request/reply, and the `Expose` event. The `<doc>` prose and unrelated protocol
declarations are omitted; wire-relevant XML attributes and child elements are
preserved. The vendored file is the generator's complete input, so regeneration
is offline and does not depend on a Git checkout or mutable upstream branch.

## Prototype coverage

The parser explicitly supports only:

- the `xcb` root with `header="xproto"`;
- a small set of unsigned/signed fixed-width scalar types and declared XID types;
- fixed request fields and byte-count padding;
- one fixed-size reply with a trailing list whose count is a preceding CARD16 or
  CARD32 field and whose elements are four bytes;
- fixed core events with the standard four-byte event header and 32-byte packet
  framing.

The generated `QueryTree` encoder/reply decoder demonstrates a fixed request,
a fixed reply prefix, and a variable-length `WINDOW` list. `QueryTree` is
re-exported through the flat public `protocol.xproto` namespace; its generated
wire implementation is not duplicated in handwritten code. The generated
`Expose` decoder demonstrates a fixed event layout. The generator deliberately
rejects enums, masks, unions, switches, expressions, alignment padding,
variable-sized nested structures, event copies, imports, extension requests,
and any unrecognized XML element or attribute. It does not guess wire layouts.

The `altenum` attribute is accepted only as non-wire alias metadata; this
prototype preserves the field's integer representation and does not emit enum
semantics.

## Regeneration and checks

From the repository root:

```sh
python3 tools/protocolgen/generate.py
python3 tools/protocolgen/generate.py --check
python3 -m unittest discover -s tools/protocolgen -p 'test_*.py'
```

The generator requires Zig 0.17.1 on `PATH` and writes
`src/protocol/generated/xproto.zig` after formatting the generated source with
`zig fmt`. `--check` performs the same generation and formatting, then compares
the result byte-for-byte without modifying files. No third-party Python packages
are required.
