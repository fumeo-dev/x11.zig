from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

import generate


class GeneratorTests(unittest.TestCase):
    def test_output_is_deterministic(self) -> None:
        first = generate.generate()
        second = generate.generate()
        self.assertEqual(first, second)

    def test_emits_request_reply_list_and_event(self) -> None:
        output = generate.generate()
        self.assertIn("pub const QueryTree = struct", output)
        self.assertIn("pub const QueryTreeReply = struct", output)
        self.assertIn("children: []u32", output)
        self.assertIn("pub const Expose = struct", output)
        self.assertIn('const request = @import("../request.zig");', output)
        self.assertIn("request.validateRequest(@This())", output)
        self.assertIn("bytes.len != 32", output)

    def test_rejects_unknown_top_level_construct(self) -> None:
        source = generate.DEFAULT_XML.read_text(encoding="utf-8")
        source = source.replace(
            '  <xidtype name="WINDOW" />',
            '  <typedef oldname="CARD32" newname="WINDOW" />',
        )
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "unsupported.xml"
            path.write_text(source, encoding="utf-8")
            with self.assertRaisesRegex(generate.UnsupportedConstruct, "top-level declarations"):
                generate.generate(path)

    def test_rejects_unsupported_field_type(self) -> None:
        source = generate.DEFAULT_XML.read_text(encoding="utf-8")
        source = source.replace('type="CARD16" name="x"', 'type="FLOAT64" name="x"', 1)
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "unsupported-field.xml"
            path.write_text(source, encoding="utf-8")
            with self.assertRaisesRegex(generate.UnsupportedConstruct, "unsupported field type"):
                generate.generate(path)

    def test_rejects_duplicate_wire_field_names(self) -> None:
        source = generate.DEFAULT_XML.read_text(encoding="utf-8")
        source = source.replace(
            '<field type="WINDOW" name="parent" altenum="Window" />',
            '<field type="WINDOW" name="root" altenum="Window" />',
        )
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "duplicate-field.xml"
            path.write_text(source, encoding="utf-8")
            with self.assertRaisesRegex(generate.UnsupportedConstruct, "duplicate field/list names"):
                generate.generate(path)

    def test_rejects_reply_that_is_not_last_wire_child(self) -> None:
        source = generate.DEFAULT_XML.read_text(encoding="utf-8")
        source = source.replace(
            "    </reply>\n  </request>",
            '    </reply>\n    <field type="CARD8" name="unexpected" />\n  </request>',
        )
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "reply-order.xml"
            path.write_text(source, encoding="utf-8")
            with self.assertRaisesRegex(generate.UnsupportedConstruct, "reply must be the final"):
                generate.generate(path)

    def test_check_mode_matches_checked_in_output(self) -> None:
        expected = generate.generate()
        self.assertEqual(expected, generate.DEFAULT_OUTPUT.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
