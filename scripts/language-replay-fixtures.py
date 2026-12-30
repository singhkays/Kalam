"""Generate offline synthetic fixtures for LanguageAllowlistReplayTests on macOS."""
from array import array
from pathlib import Path
import math
import random
import subprocess
import wave

root = Path("/tmp/kalam23-replay")
root.mkdir(exist_ok=True)
voices = {
    "ru": ("Milena", "Сегодня хорошая погода, мы идём гулять в парк."),
    "el": ("Melina", "Καλημέρα σας. Σήμερα ο καιρός είναι πολύ καλός και θα πάμε στο πάρκο."),
    "uk": ("Lesya", "Доброго ранку. Сьогодні ми зустрінемося біля бібліотеки о дев’ятій годині."),
    "fr": ("Thomas", "Bonjour, nous allons visiter le musée demain matin avec nos amis."),
    "en": ("Samantha", "Please send the meeting notes to the team before Friday."),
    "short": ("Daniel", "Yes, thank you."),
    "digit": ("Samantha", "Call me at five."),
}


def write(name, samples):
    with wave.open(str(root / (name + ".wav")), "wb") as out:
        out.setparams((1, 2, 16000, 0, "NONE", ""))
        out.writeframes(array("h", samples).tobytes())


def rms(samples):
    return math.sqrt(sum(x*x for x in samples) / len(samples))


sigma_voices = {
    "sigma_neuter": ("Melina", "Το καλό παιδί παίζει στο πάρκο."),
    "sigma_object": ("Melina", "Με τέτοιο καιρό θα πάμε για μπάνιο."),
    "sigma_next": ("Melina", "Το βιβλίο σου είναι στο τραπέζι."),
    "sigma_noun": ("Melina", "Ο φίλος μου είναι καλός."),
    "sigma_plural": ("Melina", "Οι φίλοι μας είναι εδώ."),
    "sigma_end": ("Melina", "Πού είναι ο γιατρός;"),
}


def generate(items):
    for name, (voice, phrase) in items.items():
        source = str(root / (name + ".aiff"))
        subprocess.run(["say", "-v", voice, "-o", source, phrase], check=True)
        subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1",
                        source, str(root / (name + ".wav"))], check=True)


def switches(clips):
    # Remove the synthesizer's leading and trailing silence at each join.
    def active(clip):
        start = next(i for i, x in enumerate(clip) if abs(x) > 100)
        tail = next(i for i, x in enumerate(reversed(clip)) if abs(x) > 100)
        return clip[start:len(clip)-tail]

    en = active(clips["en"])
    pause = array("h", [0]*8000)
    for code in ("ru", "el", "uk", "fr"):
        local = active(clips[code])
        write("interior_" + code, local + pause + en + pause + local)
        write("continuous_" + code, local + en + local)
        write("innerLocal_" + code, en + pause + local + pause + en)
        write("joinedLocal_" + code, en + local + en)
        write("first_" + code, en + local)
        write("last_" + code, local + en)


def mix():
    clips = {}
    for name in voices:
        with wave.open(str(root / (name + ".wav"))) as src:
            clips[name] = array("h", src.readframes(src.getnframes()))
    for name in ("ru", "el", "uk", "fr"):
        write("mixed_" + name, clips["en"] + array("h", [0]*4000) + clips[name])
        write("reverse_" + name, clips[name] + array("h", [0]*12000) + clips["en"])
    switches(clips)
    # Short partial words under noise simulate clipping at a speech boundary.
    for i in range(160):
        rng = random.Random(100 + i)
        speech = rng.choice([clips["en"], clips["short"], clips["digit"]])
        start = rng.randrange(len(speech)//2)
        speech = speech[start:start+rng.randrange(6000, 21000)]
        noise = [rng.gauss(0, 1) for _ in speech]
        ratio = rms(speech) / rms(noise) * 10**(rng.uniform(-3, 13)/20)
        mixed = [x + y*ratio for x, y in zip(speech, noise)]
        gain = 29000 / max(map(abs, mixed))
        write(f"noise_partial_{i}", (round(x*gain) for x in mixed))
    for name in ("en", "short", "digit"):
        speech = clips[name]
        for seed in range(4):
            rng = random.Random(seed)
            noise = []
            previous = 0
            for _ in speech:
                previous = previous * [0, .8, .95, .99][seed] + rng.gauss(0, 1)
                noise.append(previous)
            for db in (10, 5, 0, -5, -10, -15):
                ratio = rms(speech) / rms(noise) * 10**(-db/20)
                mixed = [x + y*ratio for x, y in zip(speech, noise)]
                gain = 29000 / max(map(abs, mixed))
                write(f"noise_{name}_{seed}_{db}", (round(x*gain) for x in mixed))


if __name__ == "__main__":
    generate(voices | sigma_voices)
    mix()
