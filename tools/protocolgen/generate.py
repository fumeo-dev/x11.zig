#!/usr/bin/env python3
"""Generate the deliberately small, deterministic xproto Zig prototype."""

from __future__ import annotations

import argparse
import re
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_XML = Path(__file__).resolve().parent / "vendor" / "xproto.xml"
DEFAULT_OUTPUT = ROOT / "src" / "protocol" / "generated" / "xproto.zig"

SCALARS = {
    "CARD8": ("u8", 1, False),
    "CARD16": ("u16", 2, False),
    "CARD32": ("u32", 4, False),
    "INT16": ("i16", 2, True),
}
IDENTIFIER = re.compile(r"[A-Za-z_][A-Za-z0-9_]*\Z")


class UnsupportedConstruct(ValueError):
    """Raised when XML lies outside the prototype's explicit supported subset."""


class FormatterError(RuntimeError):
    """Raised when the pinned Zig formatter is unavailable or fails."""


def _format_zig(source: str) -> str:
    zig = shutil.which("zig")
    if zig is None:
        raise FormatterError("Zig 0.17.1 is required to format generated Zig output")

    try:
        version = subprocess.run(
            [zig, "version"],
            check=False,
            capture_output=True,
            text=True,
        )
    except OSError as exc:
        raise FormatterError(f"cannot run Zig: {exc}") from exc

    if version.returncode != 0:
        detail = version.stderr.strip() or version.stdout.strip()
        raise FormatterError(f"cannot determine Zig version: {detail or version.returncode}")
    actual_version = version.stdout.strip()
    if actual_version != "0.17.1":
        raise FormatterError(
            f"Zig 0.17.1 is required to format generated output; found {actual_version!r}"
        )

    with tempfile.TemporaryDirectory(prefix="x11-protocolgen-") as directory:
        output = Path(directory) / "xproto.zig"
        with output.open("w", encoding="utf-8", newline="\n") as file:
            file.write(source)
        try:
            result = subprocess.run(
                [zig, "fmt", str(output)],
                check=False,
                capture_output=True,
                text=True,
            )
        except OSError as exc:
            raise FormatterError(f"cannot run zig fmt: {exc}") from exc
        if result.returncode != 0:
            detail = result.stderr.strip() or result.stdout.strip()
            raise FormatterError(f"zig fmt failed: {detail or result.returncode}")
        return output.read_text(encoding="utf-8")


@dataclass(frozen=True)
class Field:
    name: str
    xml_type: str
    zig_type: str
    size: int
    signed: bool
    offset: int


@dataclass(frozen=True)
class Pad:
    size: int
    offset: int


@dataclass(frozen=True)
class ListField:
    name: str
    xml_type: str
    zig_type: str
    element_size: int
    count_field: str
    offset: int


WirePart = Field | Pad | ListField


def _unsupported(element: ET.Element, detail: str) -> UnsupportedConstruct:
    return UnsupportedConstruct(f"unsupported <{element.tag}> construct: {detail}")


def _require_attributes(element: ET.Element, expected: set[str]) -> None:
    actual = set(element.attrib)
    if actual != expected:
        raise _unsupported(
            element,
            f"expected attributes {sorted(expected)}, found {sorted(actual)}",
        )


def _parse_u32_attribute(element: ET.Element, name: str) -> int:
    value = element.attrib[name]
    try:
        parsed = int(value, 10)
    except ValueError as exc:
        raise _unsupported(element, f"{name} must be a base-10 integer") from exc
    if parsed <= 0:
        raise _unsupported(element, f"{name} must be positive")
    return parsed


def _type_info(xml_type: str, xid_types: set[str]) -> tuple[str, int, bool]:
    if xml_type in SCALARS:
        return SCALARS[xml_type]
    if xml_type in xid_types:
        return ("u32", 4, False)
    raise UnsupportedConstruct(f"unsupported field type {xml_type!r}")


def _parse_field(element: ET.Element, xid_types: set[str], offset: int) -> Field:
    actual = set(element.attrib)
    if actual not in ({"type", "name"}, {"type", "name", "altenum"}):
        raise _unsupported(element, "expected type/name and optional altenum metadata")
    if list(element):
        raise _unsupported(element, "field elements must not contain child elements")
    name = element.attrib["name"]
    if not IDENTIFIER.fullmatch(name):
        raise _unsupported(element, f"field name {name!r} is not a Zig identifier")
    zig_type, size, signed = _type_info(element.attrib["type"], xid_types)
    return Field(name, element.attrib["type"], zig_type, size, signed, offset)


def _parse_parts(
    parent: ET.Element,
    xid_types: set[str],
    start_offset: int,
    *,
    allow_list: bool,
) -> list[WirePart]:
    offset = start_offset
    parts: list[WirePart] = []
    for element in parent:
        if element.tag == "doc":
            continue
        if element.tag == "field":
            field = _parse_field(element, xid_types, offset)
            parts.append(field)
            offset += field.size
            continue
        if element.tag == "pad":
            _require_attributes(element, {"bytes"})
            if list(element):
                raise _unsupported(element, "pad elements must not contain children")
            size = _parse_u32_attribute(element, "bytes")
            parts.append(Pad(size, offset))
            offset += size
            continue
        if element.tag == "list" and allow_list:
            _require_attributes(element, {"type", "name"})
            name = element.attrib["name"]
            if not IDENTIFIER.fullmatch(name):
                raise _unsupported(element, f"list name {name!r} is not a Zig identifier")
            children = list(element)
            if len(children) != 1 or children[0].tag != "fieldref":
                raise _unsupported(element, "lists must contain exactly one <fieldref>")
            fieldref = children[0]
            if fieldref.attrib or list(fieldref) or not (fieldref.text or "").strip():
                raise _unsupported(fieldref, "fieldref must contain one field name")
            count_field = (fieldref.text or "").strip()
            if not IDENTIFIER.fullmatch(count_field):
                raise _unsupported(fieldref, f"invalid field reference {count_field!r}")
            zig_type, element_size, signed = _type_info(element.attrib["type"], xid_types)
            if signed:
                raise _unsupported(element, "signed list elements are not supported")
            parts.append(
                ListField(name, element.attrib["type"], zig_type, element_size, count_field, offset)
            )
            continue
        raise _unsupported(element, "only field, pad, doc, and a counted reply list are supported")
    names = [part.name for part in parts if isinstance(part, (Field, ListField))]
    if len(names) != len(set(names)):
        raise UnsupportedConstruct("duplicate field/list names are not supported")
    return parts


def _parse_initial_header_pad(parent: ET.Element, construct: str) -> list[ET.Element]:
    children = [child for child in parent if child.tag != "doc"]
    if not children or children[0].tag != "pad":
        raise UnsupportedConstruct(f"{construct} must begin with the standard one-byte XML header pad")
    _require_attributes(children[0], {"bytes"})
    if children[0].attrib["bytes"] != "1" or list(children[0]):
        raise UnsupportedConstruct(f"{construct} must begin with <pad bytes=\"1\" />")
    return children[1:]


def parse_protocol(xml_path: Path) -> tuple[dict, dict]:
    try:
        root = ET.parse(xml_path).getroot()
    except (ET.ParseError, OSError) as exc:
        raise ValueError(f"cannot parse protocol XML {xml_path}: {exc}") from exc
    if root.tag != "xcb" or root.attrib != {"header": "xproto"}:
        raise UnsupportedConstruct("root must be <xcb header=\"xproto\">")

    xid_types: set[str] = set()
    requests: list[dict] = []
    events: list[dict] = []
    for element in root:
        if element.tag == "xidtype":
            _require_attributes(element, {"name"})
            if list(element):
                raise _unsupported(element, "xidtype must not contain child elements")
            name = element.attrib["name"]
            if not IDENTIFIER.fullmatch(name):
                raise _unsupported(element, f"invalid XID type name {name!r}")
            xid_types.add(name)
            continue
        if element.tag == "request":
            _require_attributes(element, {"name", "opcode"})
            name = element.attrib["name"]
            if not IDENTIFIER.fullmatch(name):
                raise _unsupported(element, f"invalid request name {name!r}")
            opcode = int(element.attrib["opcode"], 10)
            if not 0 <= opcode <= 255:
                raise _unsupported(element, "request opcode must fit CARD8")
            reply_nodes = [child for child in element if child.tag == "reply"]
            if len(reply_nodes) != 1:
                raise _unsupported(element, "prototype supports one reply per request")
            meaningful_children = [child for child in element if child.tag != "doc"]
            if meaningful_children[-1] is not reply_nodes[0]:
                raise _unsupported(element, "reply must be the final non-document request child")
            request_nodes = _parse_initial_header_pad(element, f"request {name}")
            request_holder = ET.Element("request-fields")
            for child in request_nodes:
                if child.tag != "reply":
                    request_holder.append(child)
            request_parts = _parse_parts(request_holder, xid_types, 4, allow_list=False)
            if not request_parts or any(isinstance(part, ListField) for part in request_parts):
                raise _unsupported(element, "request must contain fixed scalar fields")
            request_size = 4 + sum(part.size if isinstance(part, (Field, Pad)) else 0 for part in request_parts)
            if request_size % 4:
                raise _unsupported(element, "request size must be four-byte aligned")

            reply = reply_nodes[0]
            if reply.attrib:
                raise _unsupported(reply, "reply elements must not have attributes")
            reply_nodes_after_header = _parse_initial_header_pad(reply, f"reply for {name}")
            reply_holder = ET.Element("reply-fields")
            for child in reply_nodes_after_header:
                reply_holder.append(child)
            reply_parts = _parse_parts(reply_holder, xid_types, 8, allow_list=True)
            lists = [part for part in reply_parts if isinstance(part, ListField)]
            if len(lists) != 1 or reply_parts[-1] is not lists[0]:
                raise _unsupported(reply, "reply must end with exactly one counted list")
            list_part = lists[0]
            fixed_parts = reply_parts[:-1]
            base_size = 8 + sum(part.size if isinstance(part, (Field, Pad)) else 0 for part in fixed_parts)
            if base_size != 32:
                raise _unsupported(reply, f"fixed reply layout must end at byte 32, found {base_size}")
            if list_part.element_size != 4:
                raise _unsupported(reply, "variable list elements must be four bytes for this reply framing")
            count_fields = [
                part for part in fixed_parts
                if isinstance(part, Field) and part.name == list_part.count_field
            ]
            if len(count_fields) != 1 or count_fields[0].signed or count_fields[0].size not in (2, 4):
                raise _unsupported(list_part, "fieldref must name one unsigned CARD16/CARD32 field")
            requests.append({
                "name": name,
                "opcode": opcode,
                "request_parts": request_parts,
                "request_words": request_size // 4,
                "reply_parts": fixed_parts,
                "list": list_part,
                "base_size": base_size,
            })
            continue
        if element.tag == "event":
            _require_attributes(element, {"name", "number"})
            name = element.attrib["name"]
            if not IDENTIFIER.fullmatch(name):
                raise _unsupported(element, f"invalid event name {name!r}")
            number = int(element.attrib["number"], 10)
            if not 0 <= number <= 127:
                raise _unsupported(element, "core event number must fit the seven-bit response type")
            event_nodes = _parse_initial_header_pad(element, f"event {name}")
            holder = ET.Element("event-fields")
            for child in event_nodes:
                holder.append(child)
            parts = _parse_parts(holder, xid_types, 4, allow_list=False)
            event_size = 4 + sum(part.size if isinstance(part, (Field, Pad)) else 0 for part in parts)
            if event_size > 32:
                raise _unsupported(element, "event fields exceed the fixed 32-byte event packet")
            events.append({"name": name, "number": number, "parts": parts})
            continue
        if element.tag == "doc":
            continue
        raise _unsupported(element, "top-level declarations outside xidtype, request, event, and doc are not supported")

    if len(xid_types) != 1 or len(requests) != 1 or len(events) != 1:
        raise UnsupportedConstruct("prototype input must contain one XID type, one request/reply, and one event")
    return requests[0], events[0]


def _read_statement(field: Field, variable: str = "bytes") -> str:
    return (
        f"        const {field.name} = try readIntAt({field.zig_type}, {variable}, "
        f"{field.offset}, byte_order);"
    )


def _render_reply(request: dict) -> list[str]:
    reply_fields = [part for part in request["reply_parts"] if isinstance(part, Field)]
    list_field: ListField = request["list"]
    count_field = next(field for field in reply_fields if field.name == list_field.count_field)
    public_fields = [field for field in reply_fields if field.name != count_field.name]
    lines = ["pub const QueryTreeReply = struct {"]
    for field in public_fields:
        lines.append(f"    {field.name}: {field.zig_type},")
    lines.append(f"    {list_field.name}: []{list_field.zig_type},")
    lines += [
        "",
        "    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {",
        f"        allocator.free(self.{list_field.name});",
        "        self.* = undefined;",
        "    }",
        "};",
        "",
    ]
    return lines


def render_zig(request: dict, event: dict) -> str:
    request_fields = [part for part in request["request_parts"] if isinstance(part, Field)]
    reply_fields = [part for part in request["reply_parts"] if isinstance(part, Field)]
    list_field: ListField = request["list"]
    count_field = next(field for field in reply_fields if field.name == list_field.count_field)
    public_fields = [field for field in reply_fields if field.name != count_field.name]
    event_fields = [part for part in event["parts"] if isinstance(part, Field)]

    lines = [
        "//! Generated from the pinned xcbproto XML subset. Do not edit by hand.",
        "//! Regenerate with: python3 tools/protocolgen/generate.py",
        "//! Standard X11 request/reply/event prefixes are supplied by protocol framing.",
        "",
        'const std = @import("std");',
        'const request = @import("../request.zig");',
        "const Endian = std.builtin.Endian;",
        "const Reader = std.Io.Reader;",
        "const Writer = std.Io.Writer;",
        "",
        "fn readIntAt(",
        "    comptime T: type,",
        "    bytes: []const u8,",
        "    offset: usize,",
        "    byte_order: Endian,",
        ") !T {",
        "    var reader: Reader = .fixed(bytes[offset..]);",
        "    return try reader.takeInt(T, byte_order);",
        "}",
        "",
    ]
    lines.extend(_render_reply(request))
    lines.append(f"pub const {request['name']} = struct {{")
    for field in request_fields:
        lines.append(f"    {field.name}: {field.zig_type},")
    lines += [
        "",
        f"    pub const opcode: u8 = {request['opcode']};",
        "    pub const response_kind: request.ResponseKind = .single;",
        "    pub const Reply = QueryTreeReply;",
        "",
        "    pub fn encode(self: @This(), writer: *Writer, byte_order: Endian) !void {",
        "        try writer.writeByte(opcode);",
        "        try writer.writeByte(0);",
        f"        try writer.writeInt(u16, {request['request_words']}, byte_order);",
    ]
    for part in request["request_parts"]:
        if isinstance(part, Field):
            lines.append(f"        try writer.writeInt({part.zig_type}, self.{part.name}, byte_order);")
        elif isinstance(part, Pad):
            lines.append(f"        try writer.splatByteAll(0, {part.size});")
    lines += [
        "    }",
        "",
        "    pub fn decode(",
        "        allocator: std.mem.Allocator,",
        "        bytes: []const u8,",
        "        byte_order: Endian,",
        "    ) !Reply {",
        f"        if (bytes.len < {request['base_size']}) return error.InvalidPacket;",
        "        if (bytes[0] != 1) return error.InvalidPacket;",
        f"        const {count_field.name} = try readIntAt(",
        f"            {count_field.zig_type}, bytes, {count_field.offset}, byte_order,",
        "        );",
        f"        const extra_bytes = @as(usize, {count_field.name}) * {list_field.element_size};",
        "        const declared_words = try readIntAt(u32, bytes, 4, byte_order);",
        "        if (@as(usize, declared_words) != extra_bytes / 4) return error.InvalidPacket;",
        f"        if (bytes.len != {request['base_size']} + extra_bytes) return error.InvalidPacket;",
    ]
    for field in public_fields:
        lines.append(_read_statement(field))
    lines += [
        f"        const {list_field.name} = try allocator.alloc({list_field.zig_type}, {count_field.name});",
        f"        errdefer allocator.free({list_field.name});",
        f"        var list_offset: usize = {request['base_size']};",
        f"        for ({list_field.name}) |*item| {{",
        f"            item.* = try readIntAt({list_field.zig_type}, bytes, list_offset, byte_order);",
        f"            list_offset += {list_field.element_size};",
        "        }",
        "        return .{",
    ]
    for field in public_fields:
        lines.append(f"            .{field.name} = {field.name},")
    lines += [
        f"            .{list_field.name} = {list_field.name},",
        "        };",
        "    }",
        "",
        "    comptime {",
        "        request.validateRequest(@This());",
        "    }",
        "};",
        "",
        f"pub const {event['name']} = struct {{",
        "    sequence: u16,",
        "    send_event: bool,",
    ]
    for field in event_fields:
        lines.append(f"    {field.name}: {field.zig_type},")
    lines += [
        "",
        f"    pub const event_code: u8 = {event['number']};",
        "",
        "    pub fn decode(bytes: []const u8, byte_order: Endian) !@This() {",
        "        if (bytes.len != 32) return error.InvalidPacket;",
        "        if ((bytes[0] & 0x7f) != event_code) return error.InvalidPacket;",
        "        const response_type = bytes[0];",
        "        return .{",
        "            .sequence = try readIntAt(u16, bytes, 2, byte_order),",
        "            .send_event = (response_type & 0x80) != 0,",
    ]
    for field in event_fields:
        lines.append(f"            .{field.name} = try readIntAt({field.zig_type}, bytes, {field.offset}, byte_order),")
    lines += [
        "        };",
        "    }",
        "};",
        "",
        'test "generated QueryTree request has exact byte-order fixtures" {',
        "    const expected_little = [_]u8{ 15, 0, 2, 0, 0x44, 0x33, 0x22, 0x11 };",
        "    const expected_big = [_]u8{ 15, 0, 0, 2, 0x11, 0x22, 0x33, 0x44 };",
        "    var little_bytes: [8]u8 = undefined;",
        "    var little_writer = Writer.fixed(&little_bytes);",
        f"    try {request['name']}.encode(.{{ .{request_fields[0].name} = 0x11223344 }}, &little_writer, .little);",
        "    try std.testing.expectEqualSlices(u8, &expected_little, little_writer.buffered());",
        "    var big_bytes: [8]u8 = undefined;",
        "    var big_writer = Writer.fixed(&big_bytes);",
        f"    try {request['name']}.encode(.{{ .{request_fields[0].name} = 0x11223344 }}, &big_writer, .big);",
        "    try std.testing.expectEqualSlices(u8, &expected_big, big_writer.buffered());",
        "}",
        "",
        'test "generated QueryTree reply decodes its counted variable list in both byte orders" {',
        "    for ([_]Endian{ .little, .big }) |endian| {",
        "        var bytes: [40]u8 = @splat(0);",
        "        bytes[0] = 1;",
        "        if (endian == .little) {",
        "            bytes[4] = 2;",
        "            bytes[16] = 2;",
        "            bytes[8] = 0x04;",
        "            bytes[9] = 0x03;",
        "            bytes[10] = 0x02;",
        "            bytes[11] = 0x01;",
        "            bytes[12] = 0xdd;",
        "            bytes[13] = 0xcc;",
        "            bytes[14] = 0xbb;",
        "            bytes[15] = 0xaa;",
        "            bytes[32] = 1;",
        "            bytes[36] = 2;",
        "        } else {",
        "            bytes[7] = 2;",
        "            bytes[16] = 0;",
        "            bytes[17] = 2;",
        "            bytes[8] = 0x01;",
        "            bytes[9] = 0x02;",
        "            bytes[10] = 0x03;",
        "            bytes[11] = 0x04;",
        "            bytes[12] = 0xaa;",
        "            bytes[13] = 0xbb;",
        "            bytes[14] = 0xcc;",
        "            bytes[15] = 0xdd;",
        "            bytes[35] = 1;",
        "            bytes[39] = 2;",
        "        }",
        f"        var reply = try {request['name']}.decode(std.testing.allocator, &bytes, endian);",
        "        defer reply.deinit(std.testing.allocator);",
        "        try std.testing.expectEqual(@as(u32, 0x01020304), reply.root);",
        "        try std.testing.expectEqual(@as(u32, 0xaabbccdd), reply.parent);",
        "        try std.testing.expectEqualSlices(u32, &[_]u32{ 1, 2 }, reply.children);",
        "        bytes[4] = 0;",
        "        bytes[7] = 0;",
        f"        try std.testing.expectError(",
        f"            error.InvalidPacket, {request['name']}.decode(std.testing.allocator, &bytes, endian),",
        "        );",
        "    }",
        "}",
        "",
        'test "generated QueryTree reply accepts an empty child list in both byte orders" {',
        "    for ([_]Endian{ .little, .big }) |endian| {",
        "        var bytes: [32]u8 = @splat(0);",
        "        bytes[0] = 1;",
        f"        var reply = try {request['name']}.decode(std.testing.allocator, &bytes, endian);",
        "        try std.testing.expectEqual(@as(usize, 0), reply.children.len);",
        "        reply.deinit(std.testing.allocator);",
        "    }",
        "}",
        "",
        'test "generated QueryTree reply rejects truncated and inconsistent child lists" {',
        "    var short_header: [31]u8 = @splat(0);",
        "    short_header[0] = 1;",
        "    try std.testing.expectError(",
        f"        error.InvalidPacket, {request['name']}.decode(std.testing.allocator, &short_header, .little),",
        "    );",
        "",
        "    var truncated_children: [35]u8 = @splat(0);",
        "    truncated_children[0] = 1;",
        "    truncated_children[4] = 1;",
        "    truncated_children[16] = 1;",
        "    try std.testing.expectError(",
        f"        error.InvalidPacket, {request['name']}.decode(std.testing.allocator, &truncated_children, .little),",
        "    );",
        "",
        "    var inconsistent_length: [36]u8 = @splat(0);",
        "    inconsistent_length[0] = 1;",
        "    inconsistent_length[4] = 2;",
        "    inconsistent_length[16] = 1;",
        "    try std.testing.expectError(",
        f"        error.InvalidPacket, {request['name']}.decode(std.testing.allocator, &inconsistent_length, .little),",
        "    );",
        "",
        "    var trailing_bytes: [37]u8 = @splat(0);",
        "    trailing_bytes[0] = 1;",
        "    trailing_bytes[4] = 1;",
        "    trailing_bytes[16] = 1;",
        "    try std.testing.expectError(",
        f"        error.InvalidPacket, {request['name']}.decode(std.testing.allocator, &trailing_bytes, .little),",
        "    );",
        "}",
        "",
        'test "generated QueryTree reply reports child allocation failure" {',
        "    var bytes: [36]u8 = @splat(0);",
        "    bytes[0] = 1;",
        "    bytes[4] = 1;",
        "    bytes[16] = 1;",
        "    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });",
        "    try std.testing.expectError(",
        f"        error.OutOfMemory, {request['name']}.decode(failing_allocator.allocator(), &bytes, .little),",
        "    );",
        "}",
        "",
        'test "generated Expose decoder reads the fixed event fields in both byte orders" {',
        "    for ([_]Endian{ .little, .big }) |endian| {",
        "        var bytes: [32]u8 = @splat(0);",
        "        bytes[0] = 0x8c;",
        "        if (endian == .little) {",
        "            bytes[2] = 0x34;",
        "            bytes[3] = 0x12;",
        "            bytes[4] = 0x78;",
        "            bytes[5] = 0x56;",
        "            bytes[6] = 0x34;",
        "            bytes[7] = 0x12;",
        "            bytes[8] = 10;",
        "            bytes[10] = 20;",
        "            bytes[12] = 30;",
        "            bytes[14] = 40;",
        "            bytes[16] = 2;",
        "        } else {",
        "            bytes[2] = 0x12;",
        "            bytes[3] = 0x34;",
        "            bytes[4] = 0x12;",
        "            bytes[5] = 0x34;",
        "            bytes[6] = 0x56;",
        "            bytes[7] = 0x78;",
        "            bytes[9] = 10;",
        "            bytes[11] = 20;",
        "            bytes[13] = 30;",
        "            bytes[15] = 40;",
        "            bytes[17] = 2;",
        "        }",
        f"        const event = try {event['name']}.decode(&bytes, endian);",
        "        try std.testing.expectEqual(@as(u16, 0x1234), event.sequence);",
        "        try std.testing.expect(event.send_event);",
        "        try std.testing.expectEqual(@as(u32, 0x12345678), event.window);",
        "        try std.testing.expectEqual(@as(u16, 10), event.x);",
        "        try std.testing.expectEqual(@as(u16, 20), event.y);",
        "        try std.testing.expectEqual(@as(u16, 30), event.width);",
        "        try std.testing.expectEqual(@as(u16, 40), event.height);",
        "        try std.testing.expectEqual(@as(u16, 2), event.count);",
        "    }",
        "}",
        "",
        "test {",
        "    std.testing.refAllDecls(@This());",
        "}",
        "",
    ]
    return "\n".join(lines)


def generate(xml_path: Path = DEFAULT_XML) -> str:
    request, event = parse_protocol(xml_path)
    return _format_zig(render_zig(request, event))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xml", type=Path, default=DEFAULT_XML, help="pinned XML input")
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT, help="generated Zig output")
    parser.add_argument("--check", action="store_true", help="fail if output is stale instead of writing it")
    args = parser.parse_args(argv)

    try:
        generated = generate(args.xml)
    except (UnsupportedConstruct, ValueError, FormatterError) as exc:
        print(f"protocol generator: {exc}", file=sys.stderr)
        return 1

    if args.check:
        try:
            existing = args.output.read_text(encoding="utf-8")
        except OSError as exc:
            print(f"protocol generator: cannot read {args.output}: {exc}", file=sys.stderr)
            return 1
        if existing != generated:
            print(f"protocol generator: {args.output} is stale; run generate.py", file=sys.stderr)
            return 1
        print(f"protocol generator: {args.output} is up to date")
        return 0

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(generated, encoding="utf-8", newline="\n")
    print(f"generated {args.output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
