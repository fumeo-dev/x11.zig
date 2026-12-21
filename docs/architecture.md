# Architecture

This document describes the current implementation. It records responsibilities,
ownership, and invariants; it is not a list of proposed features. Update it when
an implementation change alters one of those contracts.

## Design intent

x11.zig is a low-level, Zig-native X11 client library. It should expose X11
concepts and protocol behavior without depending on Xlib or XCB, while keeping
ownership and transport behavior explicit.

Prefer the smallest design that preserves correctness. Keep transport, setup,
protocol definitions, packet routing, and client orchestration distinct.

## Module boundaries

```text
Display --describes--> Connection --transports bytes--> Handshake
                         ^                                  |
                         |                                  | setup result
                         |                                  v
                         +----------- Client <--------------+
                                        |
                          +-------------+-------------+
                          |                           |
                       protocol                      Inbox
                    encode/decode              frame and route raw packets
```

The diagram describes responsibility, not an exact call graph. `Client` owns
the `Connection` and `Inbox`, performs setup through `Handshake`, and delegates
wire encoding/decoding to request and event declarations in `protocol`.

| Module | Owns / does | Does not do |
| --- | --- | --- |
| `Display.zig` | Describes a Unix socket path or TCP host and port. | Parse `DISPLAY`, resolve display numbers, connect, or perform I/O. |
| `DisplayDiscovery.zig` | Parses `DISPLAY`, reads Xauthority records, and returns an explicit endpoint with matching credentials. | Mutate `Display`, open a socket, or perform the X11 handshake. |
| `Connection.zig` | Opens the endpoint and owns the stream plus reader/writer buffers. | Interpret X11 packets or perform setup. |
| `Handshake.zig` | Encodes the setup request and parses success, failure, and authentication-required responses. | Open or own the transport. |
| `protocol.zig` | Defines shared response types, request contracts, X11 errors, and the flat `protocol.xproto` namespace. | Own a connection or route packets. |
| `Inbox.zig` | Frames raw server packets, tracks request sequences, stores replies/errors, and queues events. | Own `Connection`, Cookies, or typed decoders. |
| `Client.zig` | Owns the initialized session and coordinates request submission, Cookies, replies, errors, and events. | Reimplement transport or handshake behavior. |

`Inbox` is an implementation module. Core protocol declarations are exposed
through the flat `protocol.xproto` namespace, for example
`protocol.xproto.GetGeometry` and `protocol.xproto.Expose`.

## Opening a client

`Client.open()` and `Client.openWithOptions()` are convenience APIs that open a
`Connection`, perform the X11 setup handshake, and return an initialized Client
only when the server reports success. They preserve the existing generic
`HandshakeFailed` and `AuthenticationRequired` errors for non-success statuses.
On success, the setup response is retained by the Client because it contains
server information such as screens and resource ID allocation fields.

Use `Client.openWithDiagnostics()` when the caller needs the server's setup
failure reason or authentication data. It returns an owned `OpenResult`:

- `.client` contains the initialized Client after a successful handshake.
- `.handshake` contains the non-success `Handshake.Response`, including its
  allocated `reason`; the transport has already been closed.

`OpenResult.deinit()` releases whichever resource its active variant owns.
Transport errors, I/O errors, and malformed setup responses remain ordinary
errors from `openWithDiagnostics()` rather than being represented as handshake
results. The options parameter retains the same byte-order and authorization
inputs as `Client.openWithOptions()`.

`Display` is an explicit endpoint value. Display-string parsing and Xauthority
discovery are provided separately by `DisplayDiscovery`; they are not inserted
into `Display` or `Connection.open()`.

`DisplayDiscovery.discover()` reads `DISPLAY`, parses its display and screen
numbers, resolves a TCP hostname when needed, and reads the selected
Xauthority file. `XAUTHORITY` selects the file when set; otherwise discovery
uses `$HOME/.Xauthority`. The default authorization protocol is
`MIT-MAGIC-COOKIE-1`; `discoverWithOptions()` can select another protocol and
set the maximum file size.

The Xauthority reader validates the complete file and matches records by
protocol name, display number, and connection family/address. It supports local,
IPv4, IPv6, loopback-local, and wildcard-family records. Resolved TCP addresses
are pinned into the returned endpoint so the subsequent connection uses the
same address that matched the authorization record. Missing credentials,
malformed files, and unreadable paths are errors; discovery never silently
retries without credentials.

The returned `DisplayDiscovery.Result` owns its endpoint and authorization
slices and must be deinitialized once. Its values can be passed directly to
`Client.openWithOptions()`; after that call returns, the result can be released
because the handshake has already consumed the authorization data. The parsed
screen number is retained for callers, but the current Client API does not yet
select a screen.

`Handshake.Response` intentionally remains a status-plus-optional-fields
structure and is reused directly by `OpenResult`; no parallel diagnostic
structure is introduced. The standalone `Handshake.perform()` API remains
independently usable and continues to represent success, failure, and
authentication-required outcomes.

## Resource ID allocation

The successful setup response assigns each connection a resource ID base and
mask. `Client.allocateResourceId()` allocates from that range and returns the
wire-level `u32` shared by all resource types (`Window`, `Pixmap`, `Cursor`,
and so on). The first value is the base itself (the empty subset of mask
bits); subsequent calls advance by the least significant set bit through the
mask's contiguous range.

Allocation state belongs to the Client, so IDs remain unique across different
resource types on that connection. The allocator does not track resource
creation or destruction and does not recycle IDs after a resource is freed.
When the assigned range has been consumed, `allocateResourceId()` returns
`error.ResourceIdsExhausted`. The call also observes the normal Client
ready/failed/closed lifecycle.

## Request declaration contract

A request declaration supplies compile-time metadata and wire operations:

The shared `ResponseKind` and `validateRequest()` contract is implemented
in the dependency-neutral `protocol/request.zig` module. `protocol.zig`
re-exports those declarations for existing callers; generated declarations
depend on the internal module so they can be exported through
`protocol.xproto` without creating an import cycle.

- `opcode: u8`
- `response_kind: protocol.ResponseKind`
- `Reply`, with `void` for no-reply requests
- `encode(self, writer, byte_order)`
- `decode(allocator, bytes, byte_order)` for reply-bearing requests
- optional `isFinalReply(reply)` for multiple-response requests

`protocol.validateRequest()` checks a core declaration's required shape at
compile time. Extension declarations use the separate
`protocol.validateExtensionRequest()` contract: they name a static extension
descriptor and their encoder receives the negotiated major opcode while still
writing the complete packet. `protocol.writeExtensionRequestHeader()` is available
for extensions using the conventional four-byte header, while unusual
extensions can encode their own layout. `protocol.ResponseFor(Request)`
specializes the response type for either contract, so callers do not need to name the reply
type when waiting on a Cookie.

## Value-mask and value-list encoding

X11 requests that accept a `BITMASK` followed by `LISTofVALUE` encode one
32-bit value for each set mask bit, in ascending bit order. The
`ValueList.Encoder` specializes this operation from a compile-time
field descriptor list and a typed struct. It verifies that descriptor bits
are strictly increasing, field names exist and are unique, and every typed
field is described exactly once. Values may be optional integers or enums up
to 32 bits (including signed protocol fields), or booleans. `null` omits a
field; signed values preserve their low-order wire bits. No runtime reflection
or allocation is required.

`protocol.xproto.WindowAttributes` gives the 15 core window attributes their
protocol-specific field types and mask positions. A `null` field is omitted;
an explicitly supplied zero or `false` still sets its mask bit and contributes
a value word. `CreateWindow` and `ChangeWindowAttributes` share this same
encoder and attribute declaration. This helper owns only mask construction
and ordered serialization; request declarations continue to own their packet
headers and request-specific length fields.

## Extension discovery and requests

Core requests remain statically described and use `Client.send()`. The core
`protocol.xproto.QueryExtension` request discovers a case-sensitive extension
name and returns its connection-specific major opcode, event base, and error
base. `Client.prefetchExtension()` queues discovery without waiting;
`Client.extensionInfo()` resolves and caches both present and absent results
for that Client. Cache capacity is reserved before a query is registered.

A copyable `Client.ExtensionInfo(Extension)` is tied to its descriptor type and
originating Client. Extension requests use the separate
`protocol.validateExtensionRequest()` contract and `Client.sendExtension()`;
the extension-owned encoder receives the negotiated major opcode and writes
the complete packet. Submitted extension requests then use the ordinary
Cookie, Inbox sequence, `wait()`, and `discard()` lifecycle. Inbox remains
unaware of extension opcodes and typed extension decoding.

Ordinary extension event/error offsets are interpreted above Inbox using the
negotiated first-event/first-error bases. GenericEvent is identified by its
extension major opcode and its own 16-bit event type, not by first-event.
Unknown X11 error codes remain available as raw values. Client validates every
complete outgoing core or extension packet before registration: it must be at
least four bytes, four-byte aligned, and no larger than the setup
`maximum_request_length`. BIG-REQUESTS framing remains deferred.

## Request lifecycle

The public request path is:

```zig
const cookie = try client.send(request);
try client.flush(); // Optional if a later wait flushes the writer.
var response = try client.wait(cookie);
defer response.deinit();
```

- `send()` checks that the Client is ready, invokes the request-owned encoder
  to produce the complete packet, checks only its minimum size, four-byte
  alignment, and server request-length limit, then registers request state and
  writes the bytes to the buffered connection writer. It does not explicitly
  flush or inspect/re-parse the encoded request header. The request declaration
  continues to own valid X11 framing.
- `flush()` sends buffered request bytes.
- `wait(cookie)` validates the typed Cookie, receives and routes packets as
  necessary, and returns the matching typed reply, X11 error, no-reply success,
  or multiple-response completion result.
- For multiple-response requests, each `wait()` consumes one reply. A later
  call returns `.done` after completion is established.
- `discard(cookie)` abandons the caller's result. It does not cancel the request
  on the X server.
- `waitEvent()` transfers the oldest queued raw event to the caller, flushing
  pending output before it blocks for input when the queue is empty.
- `poll(cookie)` returns the next completed typed result or `null` while the
  request remains pending. It checks the Inbox first and reads at most one
  currently available input chunk; it reuses the same response decoding,
  ownership, and Cookie-retirement behavior as `wait()`.
- `pollEvent()` transfers the oldest queued raw event or returns `null` after
  one non-blocking input read when no event is queued.
- `pollInput()` performs one non-blocking input read and routes every complete
  packet in that chunk. Repeated calls until `false` drain currently available
  input without decoding responses or transferring events.
- `socketHandle()` returns a borrowed handle for external read-readiness
  registration. The caller must not read, write, close, duplicate, or change
  flags on it, and must unregister it before closing the Client.

Polling is non-blocking for input only. It never flushes the writer and never
queues the `GetInputFocus` synchronization barrier used by blocking `wait()`
for certain no-reply and multiple-response requests. Call `flush()` explicitly
when requests must be sent; it remains a potentially blocking write operation.
A pending no-reply or multiple-response Cookie may therefore remain pending
until later input provides completion progress. Use `wait()` when the blocking
synchronization behavior is required.

A caller must eventually consume a result with `wait()` or abandon it with
`discard()`. Dropping a Cookie value does not notify the Client and does not
retire its request entry; unobserved entries remain owned by the Inbox until
explicitly discarded, completed, or released when the Client closes.

There is no separate no-reply `check()` method in the current API. A no-reply
`wait()` waits for completion and returns success or the associated X11 error.
A separate `check()` convenience should not be added without defining how it
relates to `wait()`, unclaimed errors, and fire-and-forget requests.

## Cookie identity

`Client.Cookie(RequestType)` is a typed, copyable opaque enum. Its current
128-bit backing value contains a Client identity in the upper 64 bits and the
full request sequence in the lower 64 bits. The Client identity distinguishes
connections within the process; it is not a secret or a security boundary.
The sequence is resolved directly against the Inbox's sequence-keyed entries,
so Cookies require no per-request random token or lookup maps. `Inbox` retains
the request type identity used to reject mismatched Cookies.

Copies of a Cookie share one request lifecycle. A Cookie from another Client,
a Cookie of the wrong request type, or a Cookie whose request was consumed or
discarded is rejected. Cookie values are opaque request handles, not
unforgeable capabilities against other code running in the same process.

Cookie identity and request retirement are separate concerns. The sequence
identifies a request; the Inbox entry's lifetime determines whether its Cookie
is still active. Unobserved-request and error-delivery behavior remains tied to
the explicit `wait()` and `discard()` lifecycle.

## Inbox and sequence tracking

The X11 wire carries only the low 16 bits of each request sequence. The Inbox
tracks four separate 64-bit watermarks; they describe different facts and must
not be substituted for one another:

- `last_sequence_sent`: highest request sequence assigned and registered. It
  does not claim that buffered request bytes have reached the socket.
- `last_sequence_read`: full sequence reconstructed from the most recently
  read reply, error, or sequence-bearing event. `KeymapNotify` has no sequence
  and does not advance it.
- `last_sequence_expected`: latest sequence that can act as a response/progress
  reference for reconstructing future 16-bit values. Registering a reply-
  producing request advances it immediately; incoming packet progress advances
  it when a newer sequence is observed. No-reply requests do not advance it.
- `last_sequence_done`: highest contiguous sequence known to have completed on
  the server. A packet with sequence N proves requests below N are complete.
  A single reply or error completes N; a multiple-response request remains
  incomplete after an ordinary reply and becomes complete when Client identifies
  its final reply or a later packet proves progress beyond it.

The Inbox reconstructs each sequence relative to `last_sequence_read`, then
checks it against `last_sequence_sent`. The no-reply send window is bounded by
the distance from `last_sequence_expected`: reply-producing requests establish
new references themselves, while a run of no-reply requests eventually needs a
`GetInputFocus` request. At a distance of `0xfffd`, Client queues that ordinary
single-reply barrier before another no-reply request; no request may be assigned
once the distance reaches `0xffff`. Waiting for a no-reply request queues the
barrier when no later response/progress reference exists. A multiple-response
request without an `isFinalReply()` discriminator uses the same barrier; a
request with that discriminator can wait for its terminal reply directly.

`GetInputFocus` is not a special Inbox request. Client registers it as an
ordinary single-reply request and immediately discards it. The Inbox therefore
uses the same entry, packet-draining, completion, and tombstone-retirement paths
for synchronization as it does for application requests.

`entries` is a sequence-keyed map and its key is the authoritative request
identity. `Packet` stores only packet kind and owned bytes; it does not duplicate
the sequence. `Entry` retains only request-specific state such as its response
kind, request-type identity, queued packets, and discarded state. Multi-reply
completion is derived from the shared watermark and response queue.

The discarded-request min-heap stores the sequences of tombstones in
minimum-first order. Callers may discard Cookies out of sequence order, while
completion advances monotonically; the heap lets the Inbox retire every
completed tombstone without scanning the request map on every packet. The
request entry remains authoritative for routing late packets. The heap is
bounded by the number of outstanding discarded requests, and completion
progress removes its minimum entries as soon as they are safe to retire.

The Inbox uses one incremental parser for blocking and non-blocking input.
`readBuffer()` exposes fixed staging storage for a transport read;
`receiveAvailable(count)` feeds the filled prefix into the parser, which retains
partial 32-byte headers and payloads across calls. `pollInput()` drives this path
without blocking. `Inbox.receive(reader)` uses the same parser but reads only the
bytes needed to complete one packet, so a blocking wait can finish a packet
previously left partial by polling. Header length and configured packet-size
validation happen before payload allocation or sequence advancement. Retained
packets allocate their complete byte buffer once; discarded responses drain
without retaining payload storage. If a Cookie is discarded during partial
payload reception, the partial allocation is released and the remaining bytes
are drained. Allocation failure preserves staged input and parser offsets for
retry. The Inbox stores raw packets only; typed reply validation and decoding
remain in `Client` and the request declaration.

The event FIFO and each entry's response FIFO use `std.Deque`. The Inbox owns
queued packet payloads: `popEvent()` transfers an event to its caller, while
consuming a response releases its packet. Inbox deinitialization releases all
queued payloads before releasing each Deque's backing storage. `discard()`
likewise releases the abandoned entry's queued responses.

Replies and events share one ordered byte stream. `GenericEvent` has a
variable-length payload and is framed using its length field. Before reading a
variable-length payload or allocating its retained packet, Inbox checks the
complete packet size (including the fixed 32-byte header) against
`Client.OpenOptions.max_packet_size`. The 64 MiB default accommodates a raw
3840x2160 32-bit pixel payload (about 31.6 MiB) with headroom. Applications
that legitimately receive larger replies can raise it when opening the Client.
Values below 32 bytes are rejected as `InvalidMaxPacketSize`. The same limit
applies to replies and GenericEvent packets, including replies for discarded
requests that would otherwise be drained without allocation. Oversized packet
headers return `PacketTooLarge` before sequence state is advanced or payload
bytes are read. This is a library safety limit, not an X11 protocol maximum.

The client-selected byte order remains fixed for the lifetime of the connection;
transferred Events retain it so they can be decoded after Client closes.

## Ownership and lifetime

| Value / resource | Owner | Lifetime rule |
| --- | --- | --- |
| `Display` path and host slices | Caller | Borrowed; must remain valid while opening the connection. |
| Allocator and `Io` | Caller | Borrowed by the library; must outlive resources created with them. |
| Stream and connection buffers | `Connection` (then `Client`) | Released by `Connection.close()` or the owning Client. A live Connection is an owning value and must not be copied. |
| Socket handle | `Connection`; borrowed by `Client.socketHandle()` | Valid only while the Client is open. External code may register readiness but must not perform I/O, close it, duplicate it, or change its flags. |
| Setup response | `Client` after open | Released by `Client.close()`. A standalone `Handshake.Response` owns its allocated fields and must be deinitialized once. |
| Inbox entries and queued packets/events | `Inbox` (owned by Client) | Released when consumed/retired or when the Inbox is deinitialized. |
| Cookie | Caller value; request state belongs to Client/Inbox | Copying the value does not copy or extend the request lifecycle. |
| Decoded response | Caller | Owns decoded allocations and must call `deinit()` exactly once. |
| Transferred event | Caller | Owns raw packet bytes and must call `deinit()` exactly once. |

An initialized Client is single-threaded and must not be copied. Its lifecycle is
one mutually exclusive state:

- `ready`: operations may be attempted.
- `failed: anyerror`: a fatal operation failed; the first cause is retained
  and returned by every later operation until the Client is closed.
- `closed`: all Client-owned resources have been released; later operations
  return `ClientClosed`.

The only transitions are `ready -> failed`, `ready -> closed`, and
`failed -> closed`. A later failure never replaces the first cause, and a
closed Client cannot become failed or ready again. `Client.close()` is
idempotent, transitions either a ready or failed Client to closed, releases the
Inbox, setup response, connection buffers, and stream, and does not flush
pending output. Outstanding Cookies become invalid. `Connection.close()`
itself is not idempotent; Client ensures it is called only once. Responses and
events transferred to callers can outlive the Client provided their allocator
remains alive.

Treat owning `Handshake.Response`, response, and event values as move-only in
practice: do not copy them and then deinitialize multiple copies.

## Error behavior

The public methods intentionally retain inferred error sets. Their failures can
include standard I/O and allocator errors, request declaration encoder/decoder
errors, and library validation errors. A single fixed public error set would
couple the API to Zig's evolving I/O error sets and prevent request declarations
from reporting their own useful errors.

The lifecycle state determines whether an error is sticky:

| Operation | Request-local errors / results | Errors that fail the Client |
| --- | --- | --- |
| `open` / `openWithOptions` | Setup status is mapped to `HandshakeFailed` or `AuthenticationRequired`; `openWithDiagnostics` instead returns the owned `Handshake.Response`. `InvalidMaxPacketSize` and connection/setup errors are returned before a Client exists. | Not applicable; no Client has been returned. |
| `send` | Request encoding, sequence validation, and allocation/registration failures before the application request is written. | A connection-writer error, including failure while writing an automatic synchronization barrier. |
| `flush` | None after the Client has entered the method in the ready state. | Any writer flush error. |
| `wait` / `poll` | `InvalidCookie`, `MissingReply`, and request decoder errors. Decoder `OutOfMemory` leaves the raw reply queued for retry; other typed decode failures discard only that Cookie. X11 errors are returned in the response's `x11_error` variant, not as Client failures. `poll` additionally returns `null` while pending. | Errors from receiving/framing/routing packets, plus the `RepliesAfterFinalReply` protocol violation. |
| `waitEvent` / `pollEvent` | Transfer an owned queued event; `pollEvent` returns `null` when no event is available after its single non-blocking read. | `waitEvent` can fail while flushing or receiving; `pollEvent` follows `pollInput` error behavior. |
| `pollInput` | `OutOfMemory` preserves staged bytes for retry; `PollUnavailable` reports that the supplied `Io` cannot perform a timed read and does not fail the Client. | Other transport, EOF, or framing errors. |
| `socketHandle` | Returns a borrowed handle while the Client is ready. | `ClientClosed` or the retained first fatal Client error. |
| `discard` | Invalid/consumed Cookies and allocation failure while preparing a discard. Discard abandons the Cookie; it does not cancel the server request. | No additional transport operation is performed. |
| `close` | No error result; closing does not flush pending output. | Transitions to `closed` regardless of whether the prior state was `ready` or `failed`. |

Transport writes, flushes, and Inbox receive errors are treated as fatal because
the stream may be partially written or consumed. A `PacketTooLarge` error is
fatal for the same reason: its fixed header has been consumed but its declared
payload has not. The first fatal error is retained unchanged until `close()`;
subsequent operations return that cause without touching the connection.
After `close()`, they return `ClientClosed` instead.

Typed request decoding occurs only after Inbox has completely framed and
retained a packet. A non-allocation decoder error can therefore discard that
Cookie while preserving the stream and other outstanding Cookies. An
`OutOfMemory` decoder error leaves the packet available for a retry. A
malformed X11 error decoder result likewise affects only its Cookie, because
the fixed error packet has already been framed. A valid X11 error packet is
delivered through the matching Cookie's response and does not fail the Client.
The `RepliesAfterFinalReply` error remains fatal because it indicates that the
server continued a multiple-response stream after its declared terminal reply.


## Core error codes and key/button state

`protocol.X11Error.code` uses the non-exhaustive
`protocol.xproto.ErrorCode` enum for the 17 core X11 error codes. Values not
named by the core protocol, including extension error codes, remain intact as
unnamed enum values; use `@intFromEnum(err.code)` to retrieve the original
wire byte.

`protocol.xproto.KeyPress.state` uses `protocol.xproto.ModifierState`, a
16-bit packed representation of the Shift, Lock, Control, Mod1–Mod5, and
Button1–Button5 bits. The protocol requires the three high `reserved` bits to
be zero; the decoder nevertheless retains them, and `raw()` returns the full
original mask.

## Current protocol scope

The core namespace currently contains seven requests (`GetInputFocus`,
`GetGeometry`, `MapWindow`, `CreateWindow`, `ChangeWindowAttributes`,
`QueryExtension`, and generated `QueryTree`) and two core event decoders
(`Expose` and `KeyPress`). `QueryTree` exercises the generated request/reply
path through the same `Client` Cookie and response-ownership contract as
handwritten requests. The two window-attribute requests share the typed
`WindowAttributes` value-list encoder.

The generic negotiated-extension path is implemented: callers discover an
extension per Client and submit typed extension-owned packets through
`Client.sendExtension()`. Concrete extension-specific request and event
modules are not yet included and can be added incrementally.

Display-string and Xauthority discovery, resource-ID allocation, typed
core error/modifier representations, and non-blocking input polling are
implemented. Broad core or extension protocol coverage and BIG-REQUESTS
framing remain separate capabilities that do not change the existing module
boundaries.

## Remaining roadmap

Broader protocol coverage and BIG-REQUESTS framing remain tracked follow-ups.
Protocol coverage should expand incrementally from the pinned XML source and
handwritten adapters.
