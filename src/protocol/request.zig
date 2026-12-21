//! Compile-time contract shared by handwritten and generated core requests.

/// Describes how many successful responses a request produces.
pub const ResponseKind = enum {
    /// The request produces no reply; completion is established by sequence progress.
    no_reply,

    /// The request produces exactly one reply.
    single,

    /// The request may produce multiple replies before it completes.
    multiple,
};

/// Checks the compile-time shape of a core request declaration.
pub fn validateRequest(comptime Request: type) void {
    if (!@hasDecl(Request, "opcode")) {
        @compileError("request is missing `opcode`");
    }
    if (@TypeOf(Request.opcode) != u8) {
        @compileError("request `opcode` must be declared as u8");
    }
    if (!@hasDecl(Request, "response_kind")) {
        @compileError("request is missing `response_kind`");
    }
    if (@TypeOf(Request.response_kind) != ResponseKind) {
        @compileError("request `response_kind` must be protocol.ResponseKind");
    }
    if (!@hasDecl(Request, "Reply")) {
        @compileError("request is missing its nested `Reply` type");
    }
    if (!@hasDecl(Request, "encode")) {
        @compileError("request is missing `encode`");
    }

    if (Request.response_kind == .no_reply) {
        if (Request.Reply != void) {
            @compileError("no-reply requests must declare Reply = void");
        }
        if (@hasDecl(Request, "decode")) {
            @compileError("no-reply requests must not declare `decode`");
        }
    } else {
        if (Request.Reply == void) {
            @compileError("reply-bearing requests must declare a non-void Reply");
        }
        if (!@hasDecl(Request, "decode")) {
            @compileError("reply-bearing requests must declare `decode`");
        }
    }

    if (@hasDecl(Request, "isFinalReply") and Request.response_kind != .multiple) {
        @compileError("`isFinalReply` is only valid for multiple-response requests");
    }
}
