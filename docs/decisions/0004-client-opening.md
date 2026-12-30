# ADR 0004: Unified Client opening and display resolution

- **Status:** Accepted
- **Date:** 2026-12-29
- **Issue:** [#70 — Refactor Client opening and display resolution](https://github.com/fumeo-dev/x11.zig/issues/70)
- **Supersedes:** The public opening workflow established by [ADR/history for #33 and PR #64](https://github.com/fumeo-dev/x11.zig/pull/64). This does not invalidate the original implementation; it replaces its public orchestration model.

## Context

The current public workflow requires callers to coordinate two operations:

1. `DisplayDiscovery.discover()` reads `DISPLAY`, resolves an endpoint, and selects Xauthority credentials.
2. `Client.openWithOptions()` opens the endpoint and performs the X11 setup handshake.

The current `Display` is an explicit Unix/TCP endpoint union. `Client` also has three overlapping construction APIs: `open()`, `openWithOptions()`, and `openWithDiagnostics()`. The parsed screen number is returned by discovery but is not applied as the Client's default screen. `Connection.open()` is another public operation named `open`, despite creating only a transport connection.

The first display-discovery implementation was a useful step and is already merged through PR #64. The next design should make the ordinary application path simple without collapsing the existing Display, Connection, Handshake, and Client responsibilities.

The implementation also needs to support the filesystem arrangement used by native Termux:X11. Its socket is located under `$TMPDIR/.X11-unix/X<N>`. In PRoot environments, the path visible inside the container must correspond to the host temporary directory; Termux:X11 documents `--shared-tmp` and a custom `TMPDIR` as the relevant alternatives. A hardcoded `/tmp/.X11-unix` is therefore insufficient.

## Decision

### 1. One public Client constructor

`Client.open()` is the only public function that constructs an initialized `Client`.

The configuration type is named `Client.Options`:

```zig
pub const Options = struct {
    display: Display.Target = .environment,
    environ_map: *const std.process.Environ.Map,
    byte_order: std.builtin.Endian = .native,
    authorization: Authorization = .automatic,
    max_packet_size: usize = Inbox.default_max_packet_size,
};

pub fn open(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
) !Client;
```

The environment map is required, including when the caller supplies a display name or direct endpoint. This keeps the environment dependency explicit and gives the resolver one consistent source for `DISPLAY`, `XAUTHORITY`, `HOME`, and `TMPDIR`. The library must not read process-global environment state implicitly. `std.process.Init` supplies `environ_map`; the map provides `get()` for lookups.

`Client.open()` does not retain the environment map. It reads the required values during the call and owns or releases any temporary data it creates.

Remove these public Client construction APIs:

- `Client.openWithOptions()`
- `Client.openWithDiagnostics()`
- `Client.OpenOptions`
- `Client.OpenResult`

`Client.Options` replaces `OpenOptions`; the authorization policy replaces the pair of raw authorization slices. The maximum packet-size option remains part of the contract.

The public result remains `!Client`. Server setup statuses map to `HandshakeFailed` and `AuthenticationRequired`. The detailed `Handshake.Response`, including a server-provided failure reason, remains available to callers that deliberately use `Handshake.perform()` directly. Do not add an optional diagnostics out-parameter or a result union to the ordinary Client API.

### 2. Display is a namespace with distinct values

`Display.zig` becomes a namespace module. It publicly declares the concepts applications need, but does not publicly re-export the resolver or Xauthority implementation.

The public concepts are:

- `Display.Target`: what the application asks the Client to connect to.
- `Display.Name`: a parsed X display name.
- `Display.Endpoint`: a concrete Unix or TCP endpoint.
- `Display.DirectEndpoint`: an explicit endpoint together with the Xauthority display number and default screen number needed when no display name is available.

The proposed public shape is:

```zig
pub const Target = union(enum) {
    environment,
    name: []const u8,
    endpoint: DirectEndpoint,
};

pub const Endpoint = union(enum) {
    unix: []const u8,
    tcp: Tcp,
};

pub const Tcp = struct {
    host: []const u8,
    port: u16,
};

pub const DirectEndpoint = struct {
    endpoint: Endpoint,
    display_number: u16 = 0,
    screen_number: u16 = 0,
};

pub const Name = @import("Display/Name.zig").Name;
```

The exact declaration placement may be adjusted to keep imports acyclic, but these public names and distinctions are the contract.

`Display.Name` is a parsed borrowed value with these fields:

```zig
pub const Name = struct {
    pub const Protocol = enum {
        local,
        unix,
        tcp,
        inet,
        inet6,
    };

    protocol: Protocol,
    host: ?[]const u8,
    display_number: u16,
    screen_number: u16,

    pub fn parse(value: []const u8) ParseError!Name;
};
```

`Display.Name.parse()` is pure. It parses and validates a borrowed string; it does not access environment variables, the filesystem, DNS, or sockets. Its parsed host slice borrows the input string. A missing host selects `.local` unless the syntax explicitly selects `.unix`; a host without a protocol prefix selects `.tcp`. The parser records the protocol constraint, host (when present), numeric display number, and numeric screen number. Omitted screen numbers mean screen zero.

`Display.Endpoint` describes a concrete transport. A display-name TCP port is derived as `6000 + display_number` with checked arithmetic. A direct TCP endpoint already supplies its port; its `display_number` is separate metadata for Xauthority matching and is not inferred from that port.

`Display.Target.endpoint` is the supported way to specify an arbitrary socket path. Do not guess whether an arbitrary string is a display name or a socket path.

### 3. Display-name grammar

Support the useful X display forms below:

| Form | Meaning |
| --- | --- |
| `:N[.S]` | Local display; Unix candidates first, then loopback TCP fallback. |
| `host:N[.S]` | TCP to a hostname or numeric address. |
| `tcp/host:N[.S]` | TCP, either address family. |
| `inet/host:N[.S]` | IPv4-only TCP. |
| `inet6/host:N[.S]` | IPv6-only TCP. |
| `unix/:N[.S]` | Unix-domain socket only. |
| `local/:N[.S]` | Platform-preferred local transport; on supported Linux/Android environments, Unix first and loopback TCP second. |

Retain the existing `unix:N` and `local:N` shorthand accepted by the current parser. A hostname with no explicit protocol means TCP. An empty host means a local display. Reject unsupported DECnet syntax explicitly.

Support bracketed IPv6. Also support unbracketed IPv6 only when the final `:display[.screen]` suffix can be separated unambiguously and the preceding host validates as an IPv6 literal. Bracketed IPv6 remains the recommended spelling. Scoped IPv6 addresses must be validated/resolved at the appropriate resolver stage rather than treated as ordinary DNS hostnames.

Parse display and screen numbers as decimal integers, rejecting empty, signed, non-decimal, and out-of-range values. Canonicalize display numbers before Xauthority comparison: `:09` and `:9` identify display number 9 and must match the same authority record. A TCP port overflow is a resolution error; it must never wrap. A local Unix display with a number too large for TCP may still attempt its Unix socket, but it must not manufacture an invalid fallback port.

### 4. Internal source layout and module boundaries

The intended layout is:

```text
src/
├── Client.zig
├── Display.zig
├── Display/
│   ├── Name.zig
│   ├── Resolver.zig
│   └── Xauthority.zig
├── Connection.zig
├── Handshake.zig
├── Inbox.zig
├── protocol.zig
└── root.zig
```

`Resolver` and `Xauthority` are internal implementation modules. They are not public fields of the `Display` namespace and applications do not call them.

The boundaries remain:

| Component | Responsibility |
| --- | --- |
| `Display.Name` | Pure display-name parsing and validation. |
| `Display.Resolver` | Read supplied environment values, build ordered transport candidates, resolve DNS, and associate each concrete candidate with its Xauthority address identity. |
| `Display.Xauthority` | Read and strictly parse the authority database, then select a credential for one concrete candidate and display number. |
| `Connection` | Establish and own a transport stream and its I/O buffers. It does not parse DISPLAY or Xauthority. |
| `Handshake` | Encode the setup request and parse the server's setup response over an existing Connection. |
| `Client` | Orchestrate opening and own the initialized session, setup response, Inbox, and request lifecycle. |

`root.zig` continues to export `Client`, `Connection`, `Display`, `Handshake`, and `protocol`. The `Display` export changes from importing the old `.Display` union declaration to importing the namespace module. `DisplayDiscovery` is removed from the root public API and its separate discovery-result workflow is removed.

Rename the low-level `Connection.open()` function to `Connection.connect()`. Keep `Handshake.perform()` as the public low-level setup operation. The rule is one public Client constructor, not one monolithic module and not removal of useful low-level APIs.

The existing `CONTRIBUTING.md` recommends a primary module with a matching directory for related implementation details (`Display.zig` plus `Display/Parser.zig`). The proposed layout follows that repository convention.

### 5. Candidate resolution, Termux, and PRoot

Resolution produces an ordered list of concrete candidates. A candidate carries both the concrete endpoint to connect to and the address-family/address bytes used for Xauthority matching. For TCP, candidates use resolved numeric IP addresses, not the original hostname, so the address authenticated is the address actually passed to the connector.

For a local display:

1. If `TMPDIR` is present and is a usable absolute directory, try `$TMPDIR/.X11-unix/X<N>` first.
2. Try `/tmp/.X11-unix/X<N>` next unless it is the same candidate after simple trailing-slash normalization.
3. For an unqualified or `local` target, try loopback TCP candidates after Unix candidates fail to establish a transport.
4. For an explicit `unix` target, do not add TCP candidates.

This common TMPDIR-first strategy avoids compile-time Termux detection and supports ordinary Linux, native Termux, and PRoot when the relevant path is visible inside the running environment. An unusable, empty, or relative optional `TMPDIR` is skipped; it must not prevent the standard `/tmp` candidate from being tried. Do not hardcode `$PREFIX`, create socket directories, change permissions, or infer that a host path is visible inside PRoot.

Termux:X11 documents `$TMPDIR/.X11-unix/X<N>` and explains that PRoot should use `--shared-tmp` or set `TMPDIR` to the directory corresponding to `/tmp` inside the container. The client cannot compensate for different mount namespaces, inaccessible paths, or SELinux restrictions.

Validate filesystem Unix socket paths against the target platform's `UnixAddress` path limit before attempting a connection. On Linux/Android filesystem sockets, the pathname must fit in `sockaddr_un.sun_path`, including the terminating NUL. Deduplicate equivalent generated paths. A direct endpoint path is validated by the same rules.

For remote hostnames, resolve all supported addresses subject to the selected family constraint and preserve resolver order. A local loopback TCP candidate is associated with both its concrete Internet-family identity and the machine's `FamilyLocal` identity where appropriate. IPv4-mapped IPv6 addresses are normalized consistently for Xauthority matching.

Explicit transport protocols do not silently switch families or transport kinds. Try another candidate only when transport establishment fails. Once a transport has been established, authorization lookup or X11 setup failure is returned; do not silently try a different endpoint or downgrade authentication.

Zig's `std.Io.net.HostName.lookup()` returns concrete address results through a caller-provided queue. Use those concrete addresses to connect, rather than resolving once for authorization and then allowing a second hostname resolution to choose a different address. Do not mistake `Stream.socket.address` for the remote peer address; the threaded POSIX implementation records the local socket address there.

### 6. Authorization policy

Add nested `Client.Authorization` and `Client.Credential` types:

```zig
pub const Authorization = union(enum) {
    automatic,
    required,
    none,
    explicit: Credential,
};

pub const Credential = struct {
    protocol_name: []const u8,
    protocol_data: []const u8,
};
```

The default is `.automatic`. Automatic selection initially supports `MIT-MAGIC-COOKIE-1`; do not claim automatic support for other authentication mechanisms until their semantics are implemented and tested. Callers can pass another protocol explicitly.

Policies:

- `.automatic`: use a matching credential when one exists; when the default authority database is absent or a valid database has no matching record, send empty authorization data and let the server decide.
- `.required`: require a matching credential; absence of a source or matching record is an error before setup is sent.
- `.none`: skip Xauthority access and deliberately send empty authorization data.
- `.explicit`: send the caller-supplied protocol name and data; do not read Xauthority.

Authority filename selection uses the supplied map: a non-empty `XAUTHORITY` value takes precedence; otherwise use `$HOME/.Xauthority` when `HOME` is non-empty. If neither is available, there is no default authority source. An empty `XAUTHORITY` value is invalid configuration.

Distinguish an absent default `$HOME/.Xauthority` from a missing explicitly configured `XAUTHORITY` path. Under `.automatic`, a missing default file means no credentials are available and empty authorization may be attempted. A configured `XAUTHORITY` path that cannot be read is an error; do not silently ignore a path the caller explicitly selected. Under `.required`, no available default source or no matching record is an error. Unreadable and malformed files are errors under both automatic and required policies.

Read the authority file with a fixed internal size bound (initially 1 MiB, matching the current implementation); do not expose a new public file-size option without a demonstrated need. Parse the entire file, including trailing records, even after finding a candidate match, so a malformed/truncated suffix is not accepted as a valid database.

Match records by protocol name, canonical numeric display number (an empty number is a wildcard), address family, and address. Support `FamilyLocal`, IPv4, IPv6, IPv4-mapped IPv6, and `FamilyWild`. Use the candidate's concrete IP identity for network records and the local hostname for `FamilyLocal`. Preserve deterministic file-order selection among multiple matching records for one candidate. When several transport candidates exist under `.automatic`, try candidates with a matching credential before candidates that would use empty authorization, preserving resolver order within each group. Under `.required`, candidates without a matching record are not connected; if no candidate has a matching record, return `NoMatchingAuthority`. Keep the selected authorization data owned by temporary opening state until the setup request has consumed it; do not retain the authority file or its unselected records in the returned Client.

Validate authorization protocol-name and data lengths before encoding the setup request. `.explicit` slices, environment-map values, display-name strings, and direct-endpoint strings are borrowed only for the duration of `Client.open()`; the Client must not retain them after success.

Never retry without credentials after a server rejects a supplied credential. An `.authenticate` setup response becomes `AuthenticationRequired` from `Client.open()`.

### 7. Client screen selection and ownership

The parsed screen number (or the direct endpoint's explicit screen number) becomes Client state. On successful setup, validate that the server supplied at least one screen and that the requested index is within `Handshake.Response.roots`. Return `NoScreens` or `InvalidScreenNumber` rather than silently selecting screen zero or indexing out of bounds.

Store the selected index as a `usize` and expose:

```zig
pub fn defaultScreenIndex(self: *const Client) usize;
pub fn defaultScreen(self: *const Client) *const Handshake.Response.Screen;
```

`defaultScreen()` returns a borrowed pointer into the Client-owned setup response. It remains valid only while the Client remains open. The existing `setup` response remains available; no screen array is duplicated or reordered.

Ownership after `Client.open()` succeeds:

| Resource | Owner / lifetime |
| --- | --- |
| Client connection and stream buffers | `Connection`, then Client; released by `Client.close()`. |
| Successful `Handshake.Response` and its screens | Client; released by `Client.close()`. |
| Inbox and queued packet state | Client; released by `Client.close()`. |
| Default screen index | Stored value in Client. |
| Environment map | Borrowed for the duration of `open()` only; never retained. |
| Display name, endpoint strings, explicit credentials | Borrowed for the duration of `open()` only; never retained. |
| Resolver candidates, parsed Xauthority records, authority-file bytes | Temporary opening state; released before `open()` returns. |

Opening is transactional. If resolution, connection, authorization, handshake, screen validation, or Client initialization fails, all resources acquired by the attempt are released and no partially initialized Client escapes. The existing single-threaded Client contract and request/Cookie/Inbox lifetimes are unchanged.

### 8. Low-level APIs remain available

Keep these root exports:

```zig
pub const Client = @import("Client.zig");
pub const Connection = @import("Connection.zig");
pub const Display = @import("Display.zig");
pub const Handshake = @import("Handshake.zig");
pub const protocol = @import("protocol.zig");
```

`Connection.connect()` remains useful to advanced callers who need a transport without constructing a Client. `Handshake.perform()` remains independently usable for callers who intentionally compose the setup exchange and want the full `Handshake.Response` status/reason. These advanced operations do not construct a Client and therefore do not violate the one-Client-constructor rule.

Do not add a public custom-stream or existing-file-descriptor adoption API in this change. Keep the internal seams small enough that such an API can be designed later with explicit stream ownership and peer-identity semantics.

## Opening state machine

The high-level orchestration is:

```text
Client.Options
    |
    v
Select target (environment / name / direct endpoint)
    |
    v
Parse display name when applicable
    |
    v
Generate ordered concrete candidates and their auth identities
    |
    v
For each candidate: select its credentials, then connect
    |                               |
    | transport failure             | connection established
    +---- next candidate             v
                              Handshake.perform()
                                      |
                         +------------+------------+
                         |                         |
                      failure                   success
                         |                         |
               map setup status           validate selected screen
               and release resources               |
                                                   v
                                           initialize Client
                                                   |
                                                   v
                                              return Client
```

Only transport-establishment failures advance to another candidate. Once a connection is established, setup failures are returned; credentials are never silently removed or downgraded.

## Alternatives considered

### Keep `DisplayDiscovery` public and add a convenience wrapper

Rejected. This preserves two public ways to orchestrate the same lifecycle and forces applications to understand the discovery result type. Discovery is an implementation responsibility of `Client.open()`.

### Make `Display` a larger endpoint union

Rejected. A target request, parsed display name, and concrete endpoint are not interchangeable values. A namespace with explicit types keeps those concepts distinct and provides a natural place for pure parsing without turning the endpoint itself into an environment or discovery manager.

### Put parsing, Xauthority, and sockets into `Connection`

Rejected. `Connection` owns transport and I/O buffers; it should not interpret DISPLAY, read configuration files, or implement X11 authentication policy.

### Make `Client.open()` a monolithic implementation

Rejected. One public function does not require one module to own every operation. Keep the Display, Connection, Handshake, and Client boundaries and let Client coordinate them.

### Remove `Connection` and `Handshake` from root exports

Rejected for this change. The repository's architecture guide and `examples/handshake.zig` explicitly demonstrate `Handshake.perform()` as independently usable. No existing ADR requires these modules to become private. Keep their low-level role and correct the misleading `Connection.open()` name.

### Always use `/tmp/.X11-unix`

Rejected. This is wrong for native Termux:X11 and some PRoot arrangements. Use the injected `TMPDIR` as the first candidate, then the conventional `/tmp` path.

### Detect Termux with compile-time platform branches

Rejected initially. The socket location is already described by runtime environment and filesystem visibility. A TMPDIR-first resolver works across Termux and PRoot without hardcoding `$PREFIX` or relying on an OS-tag heuristic.

### Resolve a hostname once for Xauthority and again when connecting

Rejected. Different DNS answers could be authenticated and connected to. Generate concrete address candidates once and use each same candidate both for its Xauthority identity and its connection attempt.

### Retry without credentials after setup rejection

Rejected. This silently weakens the caller's selected authentication policy and can conceal a bad cookie or server configuration. Missing credentials under `.automatic` may lead to an initial empty-authorization attempt; a server rejection is not permission to retry without credentials.

### Expose diagnostics through a result union or optional out-parameter

Rejected for the ordinary Client API. The public result remains `!Client`; callers requiring detailed setup responses use `Handshake.perform()` directly.

### Add custom streams / file-descriptor adoption now

Deferred. The use case, ownership transfer, I/O buffering, and peer-address identity contract need a separate design. The current issue does not require it.

## Consequences

- Ordinary callers provide one `Client.Options` value and receive one initialized `Client`.
- Environment access is deterministic and testable because it is explicitly supplied.
- The display resolver works with native Termux and PRoot path arrangements without a Termux-specific public API.
- Xauthority matching is tied to concrete transport candidates rather than unresolved hostnames.
- The selected display screen is reflected in Client state.
- `Connection`, `Handshake`, and `Client` retain distinct ownership and protocol responsibilities.
- The public opening API is intentionally breaking before v1.0. README, examples, architecture/testing documentation, and tests must change in the same implementation series.
- Ordinary Linux CI does not establish Termux compatibility; native Termux:X11 verification remains a separate validation item.

## Validation requirements

- Pure `Display.Name` tests for supported syntax, malformed values, IPv6, numeric bounds, leading-zero canonicalization, and screen selection.
- Resolver tests for TMPDIR-first behavior, `/tmp` fallback, PRoot-visible paths, duplicate/invalid candidates, Unix path limits, explicit transport constraints, loopback fallback, and DNS family filtering.
- Candidate tests proving the same numeric TCP address is used for Xauthority matching and connection.
- Xauthority tests for all supported families, wildcard display/address matching, file-order selection, malformed/truncated suffixes, missing default file, missing explicit file, unreadable files, maximum size, and allocation-failure cleanup.
- Authorization tests for automatic, required, none, and explicit policies; invalid credentials must never trigger an unauthenticated retry.
- Client tests for environment target, explicit name/endpoint targets, selected/default screen, missing screens, out-of-range screen, and cleanup after every failure stage.
- Xvfb integration for ordinary local open and an authorization-enabled server.
- A native Termux:X11 check, documented separately from Xvfb/Linux CI, including a PRoot run where available.
- API tests and documentation checks proving that `Client.open()` is the only public Client constructor, `Connection.connect()` and `Handshake.perform()` remain available, and the old public discovery/openWith* path is gone.

## References

- [Xlib — XOpenDisplay and display-name syntax](https://xorg.freedesktop.org/releases/current/doc/libX11/libX11/libX11.html)
- [XCB public API](https://xcb.freedesktop.org/PublicApi/)
- [x11rb display parsing and connection candidate implementation](https://github.com/psychon/x11rb/tree/master/x11rb-protocol/src/parse_display)
- [x11rb Xauthority matching](https://github.com/psychon/x11rb/blob/master/x11rb-protocol/src/xauth.rs)
- [libXau XauGetBestAuthByAddr](https://manpages.debian.org/trixie/libxau-dev/XauGetBestAuthByAddr.3.en.html)
- [Termux:X11 — PRoot and TMPDIR guidance](https://github.com/termux/termux-x11#using-with-proot-environment)
- [Zig 0.17.1 `std.process.Environ`](https://izrino.github.io/zig-docs/en/0.17.1/std/process/Environ/)
- [Zig 0.17.1 `std.Io.net.HostName`](https://izrino.github.io/zig-docs/en/0.17.1/std/Io/net/HostName/)
- [Zig 0.17.1 `std.Target.Abi`](https://izrino.github.io/zig-docs/en/0.17.1/std/Target/)
- Repository convention: [`CONTRIBUTING.md` — Code Organization](https://github.com/fumeo-dev/x11.zig/blob/main/CONTRIBUTING.md)
