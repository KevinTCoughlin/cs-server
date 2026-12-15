#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Kevin T. Coughlin
"""Strict readers for what the generators write. tests/fuzz_config_test.sh
feeds them hostile values and compares what comes back with what went in.

  unit FILE              Quadlet/systemd key=value parse of a .container file.
                         Prints one JSON object per line:
                           {"key": "Environment", "name": ..., "value": ...}
                           {"key": "Volume", "source": ..., "dest": ...}
                           {"key": "<other>", "value": ...}
                         Exits 1 with a message when systemd or Quadlet would
                         read the file differently from how it was meant: an
                         unknown % specifier, a line continuation, a key
                         outside a section, an unterminated quote.
  hlds ARG...            What the HLDS engine runs from its command line after
                         hlds_run flattened it. Prints one JSON list of tokens
                         per console command.
  plist FILE             launchd plist: prints the JSON of the parsed dict.

Only the standard library: CI runs this on a stock runner.
"""

import json
import plistlib
import re
import sys

KEY_RE = re.compile(r"^[A-Za-z0-9-]+$")
# The specifiers the generators may write on purpose.
ALLOWED_SPECIFIERS = {"h"}
HOME_TOKEN = "\x00HOME\x00"


def die(msg):
    sys.stderr.write(msg + "\n")
    raise SystemExit(1)


def specifiers(text, where):
    """systemd specifier expansion: %% is a percent, %h the home directory.
    Any other specifier would change the value, so it is an error here."""
    out = []
    i = 0
    while i < len(text):
        c = text[i]
        if c != "%":
            out.append(c)
            i += 1
            continue
        if i + 1 >= len(text):
            die(f"{where}: lone % at the end of {text!r}")
        nxt = text[i + 1]
        if nxt == "%":
            out.append("%")
        elif nxt in ALLOWED_SPECIFIERS:
            out.append(HOME_TOKEN)
        else:
            die(f"{where}: systemd would expand %{nxt} in {text!r}")
        i += 2
    return "".join(out)


C_ESCAPES = {"a": "\a", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t",
             "v": "\v", "\\": "\\", '"': '"', "'": "'", "s": " "}


def split_words(value, where):
    """systemd extract_first_word(EXTRACT_UNQUOTE | EXTRACT_CUNESCAPE), the
    rule Environment= follows in systemd and in Quadlet."""
    words = []
    i = 0
    n = len(value)
    while True:
        while i < n and value[i] in " \t\n":
            i += 1
        if i >= n:
            return words
        word = []
        quote = None
        while i < n:
            c = value[i]
            if c == "\\":
                if i + 1 >= n:
                    die(f"{where}: trailing backslash in {value!r}")
                e = value[i + 1]
                if e == "x" and i + 3 < n + 1 and re.fullmatch(r"[0-9a-fA-F]{2}", value[i + 2:i + 4]):
                    word.append(chr(int(value[i + 2:i + 4], 16)))
                    i += 4
                    continue
                if e not in C_ESCAPES:
                    die(f"{where}: unknown escape \\{e} in {value!r}")
                word.append(C_ESCAPES[e])
                i += 2
                continue
            if quote:
                if c == quote:
                    quote = None
                else:
                    word.append(c)
                i += 1
                continue
            if c in "\"'":
                quote = c
                i += 1
                continue
            if c in " \t\n":
                break
            word.append(c)
            i += 1
        if quote:
            die(f"{where}: unterminated {quote} in {value!r}")
        words.append("".join(word))


def cmd_unit(path):
    raw = open(path, "rb").read()
    if b"\x00" in raw:
        die(f"{path}: NUL byte in the unit")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        die(f"{path}: not UTF-8: {exc}")
    section = None
    for number, line in enumerate(text.split("\n"), 1):
        where = f"{path}:{number}"
        stripped = line.strip()
        if not stripped or stripped[0] in "#;":
            continue
        if line.endswith("\\"):
            die(f"{where}: line continuation joins the next line: {line!r}")
        if stripped.startswith("["):
            if not stripped.endswith("]"):
                die(f"{where}: bad section header {line!r}")
            section = stripped[1:-1]
            continue
        if section is None:
            die(f"{where}: assignment outside a section: {line!r}")
        if "=" not in line:
            die(f"{where}: no '=' in {line!r} (systemd ignores the line)")
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()
        if not KEY_RE.match(key):
            die(f"{where}: bad key {key!r}")
        if key == "Environment":
            for word in split_words(value, where):
                word = specifiers(word, where)
                if "=" not in word:
                    die(f"{where}: Environment word without '=': {word!r}")
                name, val = word.split("=", 1)
                if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name):
                    die(f"{where}: bad variable name {name!r}")
                print(json.dumps({"key": key, "name": name, "value": val}))
        elif key == "Volume":
            # Quadlet keeps the raw value and quotes it into ExecStart, where
            # systemd resolves the specifiers.
            if value.startswith('"') or value.startswith("'"):
                die(f"{where}: quoted Volume= is passed to podman with the quotes: {value!r}")
            value = specifiers(value, where)
            parts = value.split(":")
            if len(parts) < 2:
                die(f"{where}: Volume= without a destination: {value!r}")
            print(json.dumps({"key": key, "source": parts[0], "dest": parts[1],
                              "options": ":".join(parts[2:])}))
        elif key in ("Image", "ContainerName", "PodmanArgs", "Description"):
            print(json.dumps({"key": key, "value": specifiers(value, where)}))
        else:
            # Resource limits (CPUQuota=200%) take no specifiers.
            print(json.dumps({"key": key, "value": value}))
    return 0


def hlds_commands(argv):
    """Engine side of the command line. Cmd_StuffCmds_f joins argv with single
    spaces and starts a new command at every " +" or " -" outside quotes
    (checked against ReHLDS in the image: "a+b" and "a-b" stay one word, a
    space before + inside quotes stays text). Each command is then tokenized
    the Quake way: whitespace, "quoted" tokens, // starts a comment."""
    text = " " + " ".join(argv)
    commands = []
    current = None
    quote = False
    i = 0
    while i < len(text):
        c = text[i]
        if c == '"':
            quote = not quote
        if not quote and c in "+-" and text[i - 1] == " ":
            if current is not None:
                commands.append(current)
            current = "" if c == "+" else None
            i += 1
            continue
        if current is not None:
            current += c
        i += 1
    if current is not None:
        commands.append(current)
    out = []
    for cmd in commands:
        tokens = []
        j = 0
        while j < len(cmd):
            while j < len(cmd) and cmd[j] <= " ":
                j += 1
            if j >= len(cmd):
                break
            if cmd.startswith("//", j):
                break
            if cmd[j] == '"':
                end = cmd.find('"', j + 1)
                if end < 0:
                    end = len(cmd)
                tokens.append(cmd[j + 1:end])
                j = end + 1
                continue
            start = j
            while j < len(cmd) and cmd[j] > " ":
                j += 1
            tokens.append(cmd[start:j])
        if tokens:
            out.append(tokens)
    for tokens in out:
        print(json.dumps(tokens))
    return 0


def cmd_plist(path):
    try:
        with open(path, "rb") as handle:
            data = plistlib.load(handle)
    except Exception as exc:  # noqa: BLE001 - any parse error is the finding
        die(f"{path}: not a valid plist: {exc}")
    print(json.dumps(data))
    return 0


def main(argv):
    if len(argv) < 2:
        die(__doc__)
    cmd = argv[1]
    if cmd == "unit" and len(argv) == 3:
        return cmd_unit(argv[2])
    if cmd == "hlds":
        return hlds_commands(argv[2:])
    if cmd == "plist" and len(argv) == 3:
        return cmd_plist(argv[2])
    die(__doc__)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
