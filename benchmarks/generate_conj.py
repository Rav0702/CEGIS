#!/usr/bin/env python3
"""Write the conjunctive variant of a set of SyGuS specs (experiment E3, granularity).

Every top-level `(constraint C_i)` of a spec is replaced by ONE `(constraint (and C_1 ... C_n))`
at the position of the first constraint. The semantics is unchanged; only the granularity
the partial-satisfaction score sees changes (n constraints -> 1).

Usage: python3 benchmarks/generate_conj.py SRC.sl [SRC.sl ...] --out DIR
       Each output keeps its file name. Also checks that splitting the conjunction back at
       its top-level `and` gives the original constraints (the "auto-split" fix).
"""
import argparse, os, sys


def forms(text):
    """Top-level s-expressions of `text` as (start, end) spans; comments skipped."""
    spans, depth, start, i, n = [], 0, None, 0, len(text)
    while i < n:
        c = text[i]
        if c == ';' and depth == 0:
            while i < n and text[i] != '\n':
                i += 1
            continue
        if c == '"':
            i += 1
            while i < n and text[i] != '"':
                i += 1
        elif c == '(':
            if depth == 0:
                start = i
            depth += 1
        elif c == ')':
            depth -= 1
            if depth == 0:
                spans.append((start, i + 1))
        i += 1
    return spans


def body_of_constraint(form):
    inner = form[1:-1].strip()
    assert inner.startswith("constraint")
    return inner[len("constraint"):].strip()


def split_top_and(c):
    """Arguments of a top-level `(and ...)`, else [c]."""
    if not (c.startswith("(") and c[1:].lstrip().startswith("and")):
        return [c]
    inner = c[1:-1].strip()[3:]
    return [inner[s:e] for s, e in forms(inner)] or [c]


def conjoin(text):
    spans = forms(text)
    cons = [(s, e) for s, e in spans if text[s + 1:e].lstrip().startswith("constraint")]
    if len(cons) < 2:
        return None, None
    bodies = [body_of_constraint(text[s:e]) for s, e in cons]
    merged = "(constraint (and " + " ".join(bodies) + "))"
    out, last = [], 0
    for k, (s, e) in enumerate(cons):
        out.append(text[last:s])
        if k == 0:
            out.append(merged)
        last = e
        # drop the newline that followed a removed constraint
        if k > 0 and last < len(text) and text[last] == '\n':
            last += 1
    out.append(text[last:])
    return "".join(out), bodies


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("src", nargs="+")
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    for p in a.src:
        text = open(p).read()
        conj, bodies = conjoin(text)
        if conj is None:
            print(f"skip (fewer than two constraints): {p}", file=sys.stderr)
            continue
        merged = body_of_constraint(next(conj[s:e] for s, e in forms(conj)
                                         if conj[s + 1:e].lstrip().startswith("constraint")))
        assert split_top_and(merged) == bodies, f"auto-split does not invert conj for {p}"
        with open(os.path.join(a.out, os.path.basename(p)), "w") as fh:
            fh.write(conj)
    print(f"wrote {a.out}")


if __name__ == "__main__":
    main()
