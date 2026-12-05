"""Generate Zig message types and field metadata from the project's protoc descriptors."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

from google.protobuf import descriptor_pool, message_factory
from google.protobuf.descriptor_pb2 import FieldDescriptorProto as Field, FileDescriptorSet


def ident(name):
    # All names originate in protoc's validated identifiers and package names.
    return '@"' + name + '"'


def enum_lines(enum, prefix):
    yield f"pub const {ident(prefix + enum.name)} = enum(i32) {{"
    for value in enum.value:
        yield f"    {ident(value.name)} = {value.number},"
    yield "    _,"
    yield "};"


def message_lines(message, prefix):
    name = prefix + message.name
    for enum in message.enum_type:
        yield from enum_lines(enum, name + ".")
    for nested in message.nested_type:
        yield from message_lines(nested, name + ".")
    yield f"pub const {ident(name)} = struct {{"
    meta = []
    for f in sorted(message.field, key=lambda field: field.number):
        kind = Field.Type.Name(f.type).removeprefix("TYPE_").lower()
        repeated = f.label == Field.LABEL_REPEATED
        in_group = f.HasField("oneof_index") and not f.proto3_optional
        optional = not repeated and (f.type == Field.TYPE_MESSAGE or f.HasField("oneof_index"))
        packed = repeated and kind not in ("message", "string", "bytes")
        if f.options.HasField("packed"):
            packed = f.options.packed
        if f.type_name:
            element = ident(f.type_name.lstrip("."))
        else:
            element = {
                "double": "f64", "float": "f32", "uint32": "u32", "uint64": "u64",
                "int32": "i32", "int64": "i64", "bool": "bool",
                "bytes": "[]const u8", "string": "[]const u8",
            }[kind]
        if repeated:
            typ, default = f"std.ArrayList({element})", ".empty"
        elif optional:
            typ, default = ("?*" if kind == "message" else "?") + element, "null"
        else:
            typ = element
            default = {"string": '""', "bytes": '""', "bool": "false",
                       "enum": "@enumFromInt(0)"}.get(kind, "0")
        yield f"    {ident(f.name)}: {typ} = {default},"
        group = str(f.oneof_index) if in_group else "null"
        meta.append(f'        .{{ .name="{f.name}", .number={f.number}, .kind=.{ident(kind)}, '
                    f'.repeated={str(repeated).lower()}, .optional={str(optional).lower()}, '
                    f'.is_packed={str(packed).lower()}, .group={group} }},')
    yield "    pub const fields = [_]Field{"
    yield from meta
    yield "    };"
    yield "};"


def populate(message, depth):
    for f in message.DESCRIPTOR.fields:
        if f.containing_oneof and f.containing_oneof.fields[-1] != f:
            continue
        if f.type == Field.TYPE_MESSAGE:
            if depth == 0:
                continue
            child = getattr(message, f.name)
            child = child.add() if f.is_repeated else child
            child.SetInParent()
            populate(child, depth - 1)
            continue
        value = {
            Field.TYPE_FLOAT: -0.625, Field.TYPE_DOUBLE: 1.125,
            Field.TYPE_BOOL: True, Field.TYPE_STRING: "PICO-测试",
            Field.TYPE_BYTES: b"\x00\x80\xff", Field.TYPE_ENUM: -9,
            Field.TYPE_INT32: -32769, Field.TYPE_INT64: -(1 << 54),
            Field.TYPE_UINT32: (1 << 31) + 3, Field.TYPE_UINT64: (1 << 62) + 5,
        }[f.type]
        if f.is_repeated:
            getattr(message, f.name).extend([type(value)(), value])
        else:
            setattr(message, f.name, value)


def golden_lines(descriptors):
    pool = descriptor_pool.DescriptorPool()
    # protoc emits all imports before the files which depend on them.
    for file in descriptors.file:
        pool.Add(file)
    yield 'const s = @import("pico_schema");'
    yield "pub const cases = .{"

    def walk(messages, prefix):
        for msg in messages:
            name = prefix + msg.name
            cls = message_factory.GetMessageClass(pool.FindMessageTypeByName(name))
            instance = cls()
            populate(instance, 2)
            wire = instance.SerializeToString(deterministic=True)
            literal = "".join(f"\\x{byte:02x}" for byte in wire)
            yield f'    .{{ s.{ident(name)}, "{literal}" }},'
            yield from walk(msg.nested_type, name + ".")

    for file in descriptors.file:
        yield from walk(file.message_type, file.package + ".")
    yield "};"


def generate(root, output, depfile, golden):
    root = root.resolve()
    files = sorted(str(p.relative_to(root)) for p in root.rglob("*.proto"))
    with tempfile.TemporaryDirectory() as tmp:
        descriptor = Path(tmp) / "schema.pb"
        subprocess.run([os.environ.get("PROTOC", "protoc"), "-I", str(root),
                        "--include_imports", f"--descriptor_set_out={descriptor}", *files], cwd=root, check=True)
        descriptors = FileDescriptorSet.FromString(descriptor.read_bytes())
    # The Zig run step also needs the contents of every imported local schema.
    def dep_path(path):
        return str(path).replace("\\", "\\\\").replace(" ", "\\ ").replace("#", "\\#").replace("$", "$$")
    depfile.write_text("protocol: " + " ".join(dep_path(root / f) for f in files) + "\n")
    if golden:
        output.write_text("\n".join(golden_lines(descriptors)) + "\n")
        return
    lines = [
        'const std = @import("std");',
        'pub const Kind = enum { double, float, uint32, uint64, int32, int64, @"bool", bytes, string, @"enum", message };',
        'pub const Field = struct { name: []const u8, number: u29, kind: Kind, repeated: bool, optional: bool, is_packed: bool, group: ?u32 };',
    ]
    for file in descriptors.file:
        assert file.syntax == "proto3"
        prefix = file.package + "."
        for enum in file.enum_type:
            lines.extend(enum_lines(enum, prefix))
        for message in file.message_type:
            lines.extend(message_lines(message, prefix))
    output.write_text("\n".join(lines) + "\n")


if __name__ == "__main__":
    generate(Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]), "--golden" in sys.argv[4:])
