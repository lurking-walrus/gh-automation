#!/usr/bin/env python3
"""Lists the destructive statements in one SQL migration.

    sql-destructive.py <file>

Prints the kinds found, separated by "; ", or nothing. Exits 0 either way, and
3 with a reason when the file cannot be read as SQL: the caller must then treat
it as unchecked, never as safe.

The text is split into tokens first, so that comment markers inside a string or
a quoted name hide nothing, and words in a real comment count for nothing.
String contents are still searched (EXECUTE 'DROP ...' runs them), and
dollar-quoted bodies are read as SQL.
"""

import re
import sys

WORD = re.compile(r"[^\W\d][\w$]*")
DOLLAR = re.compile(r"\$(?:[^\W\d]\w*)?\$")


class Unparsable(Exception):
    pass


def closing(sql, start, quote, backslash, what):
    """The index after the quote that closes the one before `start`."""
    i = start
    while i < len(sql):
        if backslash and sql[i] == "\\":
            i += 2
        elif sql[i] != quote:
            i += 1
        elif sql[i + 1 : i + 2] == quote:
            i += 2
        else:
            return i + 1
    raise Unparsable(f"unterminated {what}")


def skip_block_comment(sql, start):
    depth, i = 1, start
    while i < len(sql):
        pair = sql[i : i + 2]
        if pair == "*/":
            depth, i = depth - 1, i + 2
            if not depth:
                return i
        elif pair == "/*":
            depth, i = depth + 1, i + 2
        else:
            i += 1
    raise Unparsable("unterminated comment")


def tokenize(sql):
    """(kind, value) pairs: w(ord), q(uoted name), s(tring), b(ody), p(unct)."""
    i = 0
    while i < len(sql):
        char, pair = sql[i], sql[i : i + 2]
        if char.isspace():
            i += 1
        elif sql[i : i + 3].lower() in ('u&"', "u&'"):
            i += 2  # a Unicode-escaped name or string reads like a plain one
        elif pair == "--":
            end = re.compile(r"[\r\n]").search(sql, i)
            i = end.start() if end else len(sql)
        elif pair == "/*":
            i = skip_block_comment(sql, i + 2)
        elif char == "'":
            end = closing(sql, i + 1, "'", False, "string")
            yield "s", sql[i + 1 : end - 1].replace("''", "'")
            i = end
        elif pair.lower() == "e'":
            end = closing(sql, i + 2, "'", True, "string")
            yield "s", sql[i + 2 : end - 1].replace("''", "'")
            i = end
        elif char in '"`':
            end = closing(sql, i + 1, char, False, "quoted name")
            yield "q", sql[i + 1 : end - 1]
            i = end
        elif char == "$" and (tag := DOLLAR.match(sql, i)):
            end = sql.find(tag.group(), tag.end())
            if end < 0:
                raise Unparsable("unterminated dollar-quoted body")
            yield "b", sql[tag.end() : end]
            i = end + len(tag.group())
        elif word := WORD.match(sql, i):
            yield "w", word.group().upper()
            i = word.end()
        else:
            yield "p", char
            i += 1


# Text inside a string is often a fragment, so this reading never fails: a quote
# with no partner is skipped.
LOOSE = re.compile(r'"([^"]*)"|`([^`]*)`|([^\W\d][\w$]*)|([^\s"`\'])')


def loose_tokens(text):
    for match in LOOSE.finditer(text):
        double, back, word, punct = match.groups()
        if word:
            yield "w", word.upper()
        elif punct:
            yield "p", punct
        else:
            yield "q", double if double is not None else back


def statements(tokens):
    current = []
    for token in tokens:
        if token == ("p", ";"):
            yield current
            current = []
        else:
            current.append(token)
    yield current


def word_at(tokens, i):
    return tokens[i][1] if i < len(tokens) and tokens[i][0] == "w" else None


def alter_actions(tokens, i):
    """The comma-separated actions of the ALTER TABLE whose TABLE ends at `i`."""
    if word_at(tokens, i) == "IF" and word_at(tokens, i + 1) == "EXISTS":
        i += 2
    if word_at(tokens, i) == "ONLY":
        i += 1
    wrapped = tokens[i : i + 1] == [("p", "(")]
    i += wrapped
    i += 1  # the table, or its schema
    while tokens[i : i + 1] == [("p", ".")]:
        i += 2
    i += wrapped and tokens[i : i + 1] == [("p", ")")]
    i += tokens[i : i + 1] == [("p", "*")]
    action, depth = [], 0
    for token in tokens[i:]:
        if token == ("p", "("):
            depth += 1
        elif token == ("p", ")"):
            depth -= 1
        if token == ("p", ",") and depth == 0:
            yield action
            action = []
        else:
            action.append(token)
    yield action


def findings(tokens):
    """The destructive kinds in one statement."""
    found = set()
    for i, (kind, value) in enumerate(tokens):
        if kind != "w":
            continue
        after = word_at(tokens, i + 1)
        if value == "DROP" and after in ("TABLE", "COLUMN", "SCHEMA"):
            found.add(f"DROP {after}")
        elif value == "DELETE" and after == "FROM":
            found.add("DELETE FROM")
        elif value == "TRUNCATE":
            found.add("TRUNCATE")
        elif value == "SET" and after == "DATA" and word_at(tokens, i + 2) == "TYPE":
            found.add("ALTER COLUMN TYPE")
        elif value == "ALTER" and after == "COLUMN":
            # ALTER COLUMN name TYPE, where the name is one token, quoted or not.
            if word_at(tokens, i + 3) == "TYPE":
                found.add("ALTER COLUMN TYPE")
        elif value == "ALTER" and after == "TABLE":
            for action in alter_actions(tokens, i + 2):
                first = word_at(action, 0)
                # In ALTER TABLE, DROP takes a column unless it says CONSTRAINT;
                # the COLUMN keyword is optional. DROP DEFAULT, NOT NULL and
                # IDENTITY follow ALTER <column>, so they never start an action.
                if first == "DROP" and word_at(action, 1) != "CONSTRAINT":
                    found.add("DROP COLUMN")
                # ALTER name TYPE, the COLUMN keyword left out.
                elif first == "ALTER" and word_at(action, 2) == "TYPE":
                    if word_at(action, 1) != "COLUMN":
                        found.add("ALTER COLUMN TYPE")
    return found


def scan(tokens, depth=0):
    if depth > 8:
        raise Unparsable("too deeply nested")
    found, open_parens = set(), 0
    for statement in statements(tokens):
        found |= findings(statement)
        for kind, value in statement:
            if kind == "b":
                found |= scan(tokenize(value), depth + 1)
            elif kind == "s":
                # Read twice: with quoted names whole, and with the quote marks
                # ignored so that a stray pair cannot swallow a statement.
                for text in (value, value.replace('"', " ").replace("`", " ")):
                    for inner in statements(loose_tokens(text)):
                        found |= findings(inner)
            elif kind == "p":
                open_parens += {"(": 1, ")": -1}.get(value, 0)
                if open_parens < 0:
                    raise Unparsable("unbalanced parentheses")
    if open_parens:
        raise Unparsable("unbalanced parentheses")
    return found


def main(path):
    try:
        with open(path, "rb") as handle:
            data = handle.read()
        if b"\0" in data:
            raise Unparsable("not a text file")
        found = scan(tokenize(data.decode("utf-8-sig")))
    except (OSError, UnicodeDecodeError, Unparsable) as error:
        print(error)
        return 3
    print("; ".join(sorted(found)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
