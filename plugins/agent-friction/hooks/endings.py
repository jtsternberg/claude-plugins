"""Does an agent's last message leave the next move to a person? Patterns only."""
import re

FENCE = re.compile(r"```[\s\S]*?(?:```|$)")
DROP_LINE = re.compile(r"^\s*(?:>|STATUS: [A-Z_]+|HOTLINE_NOTE:).*$", re.M)
QUOTED = re.compile(r"`[^`\n]*`|\"[^\"\n]*\"|“[^”\n]*”")
ITEM = re.compile(r"^\s{0,3}(?:[-*+]|\d+[.)]|\(?[A-Da-d]\)|[A-D][.:])\s+\S")
LABELLED = re.compile(r"^\s*(?:(?:[-*+]|\d+[.)])\s+)?[*_]*(?:option\s+\w+\b|\(?[A-D]\)|[A-D][.:]\s)", re.I)
CHOICE_LEAD = re.compile(r"\b(?:options?|choose|choices?|pick|which|either)\b.*:[*_\s]*$", re.I)
WAITING = re.compile(
    r"\b(?:waiting (?:for|on) (?:you\b|your\b|a human|the human|a person|approval|confirmation|sign-?off|"
    r"(?:a |the |your )?(?:decision|answer|reply|go-ahead))"
    r"|awaiting (?:you\b|your\b|a human|the human|approval|confirmation|input|sign-?off|a decision|an answer)"
    r"|needs? (?:a |the )?human\b"
    r"|needs? your (?:input|decision|approval|call|confirmation|sign-?off|go-ahead|answer)"
    r"|blocked (?:on|until) (?:you\b|your\b|a human|the human)"
    r"|(?:it['’]s |that['’]s )?your call[.!]?$|up to you[.!]?$"
    r"|tell me (?:whether|which|if)\b"
    r"|(?:once|until|when) you (?:say|pick|choose|confirm|approve|answer|reply|decide|tell me)\b"
    r"|i (?:haven['’]t|have not) [^.!?\n]{0,60}\b(?:since|because|until) you\b"
    r"|(?:^|(?<=[.!?] ))reply (?:with )?(?:X|yes\b|no\b|(?:the|a|an|your|one)\b)"
    r"|next(?: for you)?[*_]*:[*_]*\s+(?:decide|choose|pick|tell|confirm|approve|answer|reply)\b"
    r"|next for you[*_]*:[*_]*\s+(?!nothing\b|none\b|no action\b)\w)", re.I)
NEGATION = re.compile(r"(?:\b(?:no|not|nothing|never|none|without|longer)\b|n['’]t\b)[^.;:]{0,25}$", re.I)
OFFER = re.compile(
    r"\b(?:(?:do you )?want me to|would you like me to|shall i\b|should i\b|do you want|"
    r"let me know (?:if|whether|which|what|how|when)|say the word|just say (?:so|the word)|"
    r"if you(?:['’]d| would)? (?:like|want|prefer)\b[^.\n]*\bi (?:can|could|will)\b|if you['’]d like)", re.I)


ASKS = re.compile(r"\b(?:reply|pick|choose|which|tell me|let me know)\b|\?", re.I)


def _is_menu(lines):
    i, items = len(lines), []
    while i > 0:
        line = lines[i - 1]
        if ITEM.match(line) or LABELLED.match(line):
            items.append(line)
        elif line.strip() and not line.startswith(("  ", "\t")):
            break
        i -= 1
    if len(items) < 2:
        return False
    return sum(bool(LABELLED.match(x)) for x in items) >= 2 or bool(i and CHOICE_LEAD.search(lines[i - 1]))


def _sentences(paragraph):
    parts = (s.strip(" *_)\"'") for s in re.split(r"(?<=[.?!])[*_)]*\s+|\n", paragraph))
    return [s for s in parts if s]


def ending(message):
    """"menu", "waiting", "question", "offer", or None for a report."""
    text = DROP_LINE.sub("", FENCE.sub("", message or "")).strip()
    if not text:
        return None
    raw = re.split(r"\n\s*\n", text)
    paragraphs = [QUOTED.sub("X", p) for p in raw]
    last = paragraphs[-1]
    # A menu at the very end, or one followed by a short line asking for the pick.
    if _is_menu(text.split("\n")) or (len(raw) > 1 and len(last) < 240 and ASKS.search(last)
                                      and _is_menu("\n\n".join(raw[:-1]).split("\n"))):
        return "menu"
    for found in WAITING.finditer(last):
        if not NEGATION.search(last[:found.start()]):
            return "waiting"
    asked = _sentences(last)[-3:]
    # A question can sit just above a short sign-off.
    if len(paragraphs) > 1 and len(last) < 240:
        asked += _sentences(paragraphs[-2])[-1:]
    if any(s.endswith("?") for s in asked):
        return "question"
    return "offer" if OFFER.search(last) else None
