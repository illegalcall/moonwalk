"""Words, names and titles in the text for the planner."""
import json
import re


def quote(value):
    """`value` as JSON with its letters as they are: Hindi as codes such as \\u0915 costs Claude three times the tokens
    and can slow the whole conversation. Characters at which splitlines() cuts stay codes, so a line stays one line."""
    return re.sub("[\x85\u2028\u2029]", lambda m: f"\\u{ord(m[0]):04x}", json.dumps(value, ensure_ascii=False))
