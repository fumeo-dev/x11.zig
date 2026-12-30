# ADR 0002: Runtime extension requests and BIG-REQUESTS

- Status: Accepted for the v1.0 architecture; BIG-REQUESTS framing deferred
  until a protocol request requires it.
- Design issue: [#38](https://github.com/fumeo-dev/x11.zig/issues/38)
- Date: 2026-12-20

## Context

Core request declarations currently provide a compile-time `opcode: u8` and a
request-owned `encode(writer, byte_order)` method. This keeps core requests
simple, but X11 extension major opcodes are assigned by the server for each
client connection. Extension event and error bases are dynamic as well.

The core `QueryExtension` request resolves an extension name to its presence,
major request opcode, first event code, and first error code. These identifiers
are connection-specific. Extension names are case-sensitive. If an extension
is present but defines no additional events or errors, the corresponding base
is zero.

Xlib uses `XQueryExtension` and extension-specific libraries. Its extension
documentation describes lazy initialization so an extension is initialized
when first used. XCB separates a static extension descriptor from negotiated
per-connection data: its protocol request descriptor carries an extension
identity, request opcode, and reply/void kind, while a generic sender handles
the request. XCB also offers a per-connection extension cache with blocking
lookup and asynchronous prefetch. x11rb follows a similar approach with its
`ExtensionManager`, which caches extension information and can prefetch
`QueryExtension` requests.

These are useful patterns, but x11.zig must preserve its own boundaries:
`Client` owns request lifecycles, `Inbox` owns raw packet routing, core requests
retain their simple compile-time contract, and the library remains single-
threaded.

## Decision

### Extensions are supported by the v1.0 architecture

Support extensions through static protocol declarations and explicit
connection-specific metadata. Do not make the core request path dynamic.

1. **Keep core requests unchanged.** Core requests continue to declare a
   compile-time `opcode: u8` and implement
   `encode(self, writer, byte_order)`. `Client.send()` remains the core request
   path and never performs extension discovery.

2. **Keep extension declarations separate.** Export core declarations through
   the existing flat `protocol.xproto` namespace. Export extension declarations
   through a separate `protocol.extensions` namespace, organized by extension.
   Each extension has a compile-time descriptor type with a static,
   case-sensitive X11 extension name.

3. **Implement the core QueryExtension request.** Expose `QueryExtension` as a
   normal core request (opcode 98) in `protocol.xproto`. Its reply contains
   `present`, `major_opcode`, `first_event`, and `first_error`. Name length is
   encoded in bytes and the name is padded to a four-byte boundary. The raw
   request remains usable directly through `Client.send()` and `Client.wait()`.

4. **Keep extension discovery state in Client.** A small per-Client manager
   caches extension lookups by their static extension name. It stores both
   pending queries and resolved results, including the result that an extension
   is absent. `prefetchExtension(Extension)` queues a normal `QueryExtension`
   request without waiting. `extensionInfo(Extension)` returns the cached
   result, waits for a prefetched query, or performs and waits for a query
   when no lookup exists. This allows callers to batch discovery requests
   without introducing hidden I/O into request submission.

   A resolved result is a copyable `ExtensionInfo(Extension)` value containing
   the major opcode, event/error bases, and originating Client identity. The
   method returns no value when the extension is absent. The descriptor type
   determines the extension at compile time; the Client identity prevents
   accidentally using a result from another connection. The cache is owned and
   released by Client. Its insertion capacity must be reserved before queuing
   a query so allocation failure cannot leave an untracked pending Cookie.

5. **Use a separate extension request contract and submission path.** An
   extension request declares its descriptor type, response kind, reply type,
   and request-owned encoder. The encoder receives the negotiated major opcode
   in addition to the writer and byte order, and writes the complete request
   packet. `protocol.validateExtensionRequest()` checks the declaration at
   compile time. `Client.sendExtension(info, request)` verifies that the
   metadata belongs to this Client, is present, and matches the request's
   compile-time extension descriptor before registering a request or writing
   bytes.

   The common extension convention places a minor opcode in the second header
   byte, and generated declarations should use that convention when specified
   by their protocol description. However, the core X11 protocol leaves the
   minor-opcode placement and interpretation to each extension. The contract
   therefore lets the extension encoder own the complete packet rather than
   requiring every extension to use one assumed header layout. A small helper
   may be provided for the common four-byte request header.

   After submission, extension requests use the existing sequence tracking,
   typed Cookie, `wait`, `discard`, and response ownership rules. Extension
   version negotiation (for example, RandR QueryVersion) remains a normal
   extension request owned by that extension's module; QueryExtension itself
   does not negotiate extension versions.

6. **Keep Inbox extension-agnostic.** Inbox continues to frame raw packets,
   track sequences, and route replies, errors, and events. It does not keep an
   extension registry or decode extension-specific types.

   - An ordinary extension event decoder uses the negotiated `first_event`
     base together with its extension-defined event offset.
   - An extension error decoder uses `first_error` and preserves unknown raw
     codes. `protocol.X11Error` continues to represent the common wire error.
   - GenericEvent (core event code 35) is different: its header identifies the
     originating extension by major opcode and carries a separate 16-bit
     extension event type. It is decoded using that pair, not `first_event`.
     Inbox already frames its variable-length payload; the extension decoder
     interprets it after `Client.waitEvent()` transfers the raw event.

7. **Enforce the ordinary outgoing request limit.** Before registering a
   Cookie or writing bytes, both `Client.send()` and `Client.sendExtension()`
   must reject a packet shorter than the four-byte request header, a packet
   whose size is not a multiple of four, and any request larger than the
   server's setup `maximum_request_length` (measured in four-byte units).
   This is a size check on the complete encoded packet; it does not inspect or
   re-parse the request header. The check preserves request-owned complete
   packet encoding and ensures an oversized request cannot leave a registered
   Inbox entry behind. It applies independently of the inbound
   `Client.Options.max_packet_size` limit.

### BIG-REQUESTS is deferred until a real need exists

The v1.0 architecture does not automatically negotiate or emit extended-
length requests. The setup response's ordinary `maximum_request_length` is
enforced for every core and extension request.

BIG-REQUESTS is not a per-request opcode feature. After the client queries `BIG-REQUESTS`, it sends `BigReqEnable` (minor
opcode 0) and receives a reply containing the extended maximum request length.
The server then permits extended-length encodings for **all** core and
extension requests. When the ordinary 16-bit request length is zero, a
32-bit request-length field is inserted immediately after it. Both the
ordinary and extended maximum lengths are expressed in four-byte units; the
extended length counts the entire request, including the inserted 32-bit
length word. The extended maximum comes from the `BigReqEnable` reply.

Xlib enables BIG-REQUESTS while opening a display, in part because delaying
enablement would change the sequence observed by `XNextRequest`. That tradeoff
is appropriate for Xlib's API. x11.zig does not expose `XNextRequest`, and its
Cookies retain full request identity, so an explicit future
`Client.enableBigRequests()` operation can negotiate the capability only when
an application needs it, without adding setup round trips to every Client.

The current request declarations own complete packet encoding. Implementing
BIG-REQUESTS correctly will therefore require a deliberate extension to the
request-framing contract so large requests can select the extended length
format consistently. Client must not silently rewrite arbitrary request
buffers or guess at header fields. Revisit this decision when a real protocol
request needs to exceed the ordinary server limit (for example, a large
property or image payload). At that point, add one Client-owned negotiated
capability and apply its limit and framing rules to both core and extension
requests. Until then, requests above the setup limit fail before registration
or transport writes.

## Alternatives considered

### Put runtime opcodes on every request

This would make every core request carry state it does not need and weaken the
existing compile-time request contract. A separate extension request contract
confines runtime metadata to extension requests.

### Resolve extensions implicitly inside Client.send()

This would hide network I/O and possible blocking inside an operation that
currently encodes, registers, and queues the supplied request. Explicit
discovery through `prefetchExtension` / `extensionInfo`, followed by
`sendExtension`, makes ordering and failure timing visible.

### Put extension metadata and typed dispatch in Inbox

Inbox's responsibility is raw framing, sequence tracking, and routing. Typed
event/error decoding above Inbox preserves the module boundary and avoids
coupling packet routing to every extension.

### Automatically enable BIG-REQUESTS during Client.open()

Xlib does this because its API exposes sequence observation and transparently
handles large request encoding. x11.zig currently has no large-payload request
and its complete-packet encoder contract would need a deliberate framing
change. An unconditional setup round trip is not justified yet.

## References

- Xlib extension initialization, `XQueryExtension`, and extension hooks:
  https://xorg.freedesktop.org/releases/current/doc/libX11/libX11/libX11.html
- X.Org overview of Xlib and XCB extension libraries:
  https://www.x.org/guide/xlib-and-xcb/
- XCB public extension cache and prefetch API:
  https://xcb.freedesktop.org/PublicApi/
- XCB protocol extension request descriptor and generic sender:
  https://wiki.freedesktop.org/xcb/ProtocolExtensionApi/
- x11rb per-connection `ExtensionManager`:
  https://docs.rs/x11rb/latest/x11rb/extension_manager/struct.ExtensionManager.html
- X11 `QueryExtension` request and reply:
  https://man.archlinux.org/man/extra/libxcb/xcb_query_extension.3.en
- X11 request encoding and extension opcode conventions:
  https://www.x.org/releases/current/doc/xproto/x11protocol.pdf
- Generic Event Extension:
  https://www.x.org/Development/Documentation/XGE/
- BIG-REQUESTS specification:
  https://xorg.freedesktop.org/releases/current/doc/bigreqsproto/bigreq.html
