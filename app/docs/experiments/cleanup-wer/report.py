"""Report corpus WER per stage from numeric Kalam audit rows."""
import argparse
import csv
import sys


def summarize(stream):
    reader = csv.DictReader(stream, strict=True)
    header = reader.fieldnames or []
    required = {"id", "stage", "words", "edits", "matchedITN"}
    if len(header) != len(set(header)) or not required.issubset(header):
        raise ValueError("Missing required counts or duplicate CSV headers")
    normalized = "normalizedWords" in header
    if normalized:
        required.add("normalizedWords")
    refs = {}
    stages = {}
    for row in reader:
        if None in row or None in row.values() or any(
            not row[key].isascii() or not row[key].isdecimal() for key in required
        ):
            raise ValueError(f"Invalid counts or row width at line {reader.line_num}")
        counts = {key: int(row[key]) for key in required}
        clip = counts["id"]
        lengths = (counts["words"], counts.get("normalizedWords"))
        if refs.setdefault(clip, lengths) != lengths:
            raise ValueError(f"Reference lengths differ at line {reader.line_num}")
        stage = stages.setdefault(counts["stage"], {})
        if clip in stage:
            raise ValueError(f"Duplicate clip and stage at line {reader.line_num}")
        stage[clip] = counts
    if not stages:
        raise ValueError("Empty audit")
    words = sum(pair[0] for pair in refs.values())
    norm_words = sum(pair[1] for pair in refs.values()) if normalized else None
    if words == 0 or norm_words == 0:
        raise ValueError("Zero corpus reference length")
    result = []
    for stage, clips in sorted(stages.items()):
        if clips.keys() != refs.keys():
            raise ValueError("Stages cover different clips")
        edits = sum(c["edits"] for c in clips.values())
        matched = sum(c["matchedITN"] for c in clips.values())
        result.append((stage, len(clips), edits, words, f"{100 * edits / words:.4f}",
                       matched, norm_words if normalized else "NA",
                       f"{100 * matched / norm_words:.4f}" if normalized else "NA"))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("detail_csv")
    args = parser.parse_args()
    try:
        with open(args.detail_csv, newline="", encoding="utf-8-sig") as stream:
            rows = summarize(stream)
    except (OSError, UnicodeError, csv.Error, OverflowError):
        parser.error("Cannot read audit CSV or compute rates")
    except ValueError as error:
        parser.error(str(error))
    if rows[0][-1] == "NA":
        print("No normalizedWords column. Normalized-reference WER unavailable.",
              file=sys.stderr)
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow(("stage", "clips", "edits", "words", "literalWERPercent",
                     "matchedITN", "normalizedWords", "normalizedReferenceWERPercent"))
    writer.writerows(rows)


if __name__ == "__main__":
    main()
