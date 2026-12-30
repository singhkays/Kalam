"""Create a small, synthetic macOS replay corpus once. Never pass user data to say."""
import array
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

# Distinct spoken and written references keep number formatting visible.
PAIRS = [
    ("The blue folder is ready for Friday.", "The blue folder is ready for Friday."),
    ("Please send twenty four files before lunch.", "Please send 24 files before lunch."),
    ("Do not restart the computer yet.", "Do not restart the computer yet."),
    ("We will meet at nine thirty tomorrow.", "We will meet at 9:30 tomorrow."),
    ("I need three hundred and sixty copies today.", "I need 360 copies today."),
    ("Open the red folder, and check the final number.", "Open the red folder, and check the final number."),
    ("Keep the lights on until the very end.", "Keep the lights on until the very end."),
    ("This order costs forty two dollars in total.", "This order costs $42 in total."),
]


def generate(root):
    root.mkdir(mode=0o700)
    for level in ("original", "normalized"):
        (root / level).mkdir()
    with tempfile.TemporaryDirectory() as tmp, (root / "references.tsv").open("w") as refs:
        for i, (spoken, written) in enumerate(PAIRS, 1):
            print(i, spoken, written, sep="\t", file=refs)
            aiff = Path(tmp) / f"{i}.aiff"
            name = f"{i:03}.wav"
            original = root / "original" / name
            subprocess.run(["say", "-v", "Samantha", "-r", "165", "-o", aiff, spoken], check=True)
            subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1",
                            aiff, original], check=True)
            with wave.open(str(original)) as source, wave.open(str(root / "normalized" / name), "wb") as dest:
                dest.setparams(source.getparams())
                samples = array.array("h", source.readframes(source.getnframes()))
                gain = 0.9 * 32767 / max(map(abs, samples))
                dest.writeframes(array.array("h", (round(x * gain) for x in samples)))


if __name__ == "__main__":
    generate(Path(sys.argv[1]))
