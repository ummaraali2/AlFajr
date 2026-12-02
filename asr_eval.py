"""
asr_eval.py

Benchmark candidate speech recognition models for Quran recitation, using
public recitation audio. No personal recordings involved.

Audio comes from EveryAyah.com, which hosts one mp3 per ayah per reciter.
Reference text comes from the Quran.com API in Uthmani script.

Run:
  modal run asr_eval.py

Leakage warning, read this before you trust the numbers
-------------------------------------------------------
The Quran-specific models below were fine-tuned on the Tarteel everyayah
dataset, which is built from this same source. So they are being tested on
something close to their training distribution, and will look better than
they really are. whisper-large-v3 (the control) had no such advantage and
will look worse than it really is.

Use these numbers as a FLOOR, not a score:
  - A Quran model that cannot win here is hopeless. Discard it.
  - A Quran model that wins here has not yet proved anything.

The gap between the best Quran model and whisper-large-v3 is the number
that matters. If it is small, just use the general model.
"""

import io
import json
import re
import unicodedata

import modal

app = modal.App("quran-asr-eval")

image = (
    modal.Image.debian_slim(python_version="3.11")
    .apt_install("ffmpeg")
    .pip_install(
        "torch",
        "transformers",
        "accelerate",
        "librosa",
        "soundfile",
        "jiwer",
        "requests",
    )
    .env({"HF_HOME": "/cache/hf"})
)

cache_vol = modal.Volume.from_name("quran-asr-cache", create_if_missing=True)

MODELS = [
    "tarteel-ai/whisper-base-ar-quran",
    "dmoayad/whisper-medium-tarteel-quraan",
    "IJyad/whisper-large-v3-Tarteel",
    "openai/whisper-large-v3",
]

# EveryAyah folder name. Different reciters, different styles and speeds.
# Husary murattal is slow and clear. Alafasy is the most common and so the
# most likely to be heavily represented in training data.
RECITER = "Husary_128kbps"

# 30 short ayahs. (surah, ayah) pairs.
TEST_AYAHS = [
    (1, 1), (1, 2), (1, 3), (1, 4), (1, 5), (1, 6), (1, 7),
    (112, 1), (112, 2), (112, 3), (112, 4),
    (113, 1), (113, 2), (113, 3), (113, 4), (113, 5),
    (114, 1), (114, 2), (114, 3), (114, 4), (114, 5), (114, 6),
    (108, 1), (108, 2), (108, 3),
    (103, 1), (103, 2), (103, 3),
    (110, 1), (110, 2),
]


# ---------------------------------------------------------------------------
# Normalization
#
# This is the SAME logic you will reimplement in Swift. Keep the two in sync.
# The app checks WHICH WORDS were said, not how well they were pronounced.
# So everything that does not change the word gets stripped.
# ---------------------------------------------------------------------------

TASHKEEL = re.compile(r"[\u064B-\u065F\u0670\u06D6-\u06ED]")
TATWEEL = re.compile(r"\u0640")
NON_ARABIC = re.compile(r"[^\u0621-\u064A\s]")


def normalize(text: str) -> str:
    """Reduce Arabic text to its bare consonantal skeleton."""
    text = unicodedata.normalize("NFC", text)
    text = TASHKEEL.sub("", text)       # harakat, tanween, shadda, sukun, superscript alef
    text = TATWEEL.sub("", text)        # the stretching character
    text = re.sub(r"[\u0622\u0623\u0625\u0671]", "\u0627", text)  # aa, a-hamza, i-hamza, wasla -> alef
    text = text.replace("\u0649", "\u064A")   # alef maqsura -> ya
    text = text.replace("\u0629", "\u0647")   # ta marbuta -> ha
    text = text.replace("\u0624", "\u0648")   # hamza on waw -> waw
    text = text.replace("\u0626", "\u064A")   # hamza on ya -> ya
    text = NON_ARABIC.sub(" ", text)
    return " ".join(text.split())


# ---------------------------------------------------------------------------
# Fetch the test set (runs on Modal, which has network access)
# ---------------------------------------------------------------------------

@app.function(image=image, volumes={"/cache": cache_vol}, timeout=60 * 20)
def build_testset() -> dict:
    """Download audio and reference text. Returns {key: {mp3, text}}."""
    import requests

    out = {}
    text_cache = {}

    for surah, ayah in TEST_AYAHS:
        key = f"{surah:03d}{ayah:03d}"

        # Reference text, one API call per surah
        if surah not in text_cache:
            url = f"https://api.quran.com/api/v4/quran/verses/uthmani?chapter_number={surah}"
            r = requests.get(url, timeout=30)
            r.raise_for_status()
            verses = r.json()["verses"]
            text_cache[surah] = {v["verse_key"]: v["text_uthmani"] for v in verses}

        text = text_cache[surah].get(f"{surah}:{ayah}")
        if not text:
            print(f"  SKIP {key}: no reference text")
            continue

        # Audio
        audio_url = f"https://everyayah.com/data/{RECITER}/{key}.mp3"
        a = requests.get(audio_url, timeout=60)
        if a.status_code != 200:
            print(f"  SKIP {key}: audio HTTP {a.status_code} from {audio_url}")
            continue

        out[key] = {"mp3": a.content, "text": text}
        print(f"  got {key}  ({len(a.content)} bytes)")

    print(f"\ntest set: {len(out)} ayahs from {RECITER}")
    return out


# ---------------------------------------------------------------------------
# Run one model
# ---------------------------------------------------------------------------

@app.function(
    image=image,
    gpu="A10G",
    volumes={"/cache": cache_vol},
    timeout=60 * 60,
)
def run_model(model_id: str, testset: dict) -> dict:
    import librosa
    import torch
    from jiwer import cer, wer
    from transformers import pipeline

    print(f"loading {model_id}")
    asr = pipeline(
        "automatic-speech-recognition",
        model=model_id,
        device=0 if torch.cuda.is_available() else -1,
        torch_dtype=torch.float16 if torch.cuda.is_available() else torch.float32,
    )

    rows = []
    for key in sorted(testset):
        item = testset[key]
        audio, _ = librosa.load(io.BytesIO(item["mp3"]), sr=16000, mono=True)

        # Some fine-tunes bake in the language token and reject the kwarg.
        try:
            res = asr(audio, generate_kwargs={"language": "arabic", "task": "transcribe"})
        except (ValueError, TypeError):
            res = asr(audio)

        hyp_raw = res["text"].strip()
        hyp = normalize(hyp_raw)
        ref = normalize(item["text"])

        rows.append({
            "key": key,
            "ref": ref,
            "hyp": hyp,
            "hyp_raw": hyp_raw,
            "wer": wer(ref, hyp) if ref else 1.0,
            "cer": cer(ref, hyp) if ref else 1.0,
        })
        print(f"  {key}  wer={rows[-1]['wer']:.3f}")

    refs = [r["ref"] for r in rows]
    hyps = [r["hyp"] for r in rows]

    return {
        "model": model_id,
        "overall_wer": wer(refs, hyps),
        "overall_cer": cer(refs, hyps),
        "rows": rows,
    }


# ---------------------------------------------------------------------------
# Driver
# ---------------------------------------------------------------------------

@app.local_entrypoint()
def main():
    print("building test set from public recitations...")
    testset = build_testset.remote()
    if not testset:
        print("test set is empty. check the URLs printed above.")
        return

    results = [run_model.remote(m, testset) for m in MODELS]

    print("\n" + "=" * 74)
    print(f"{'model':<44} {'WER':>8} {'CER':>8}")
    print("=" * 74)
    for r in sorted(results, key=lambda x: x["overall_wer"]):
        print(f"{r['model']:<44} {r['overall_wer']:>8.3f} {r['overall_cer']:>8.3f}")
    print("=" * 74)
    print("Remember: the Quran models sit near their training distribution here.")
    print("The gap to whisper-large-v3 is the number that matters.")

    with open("asr_eval_results.json", "w", encoding="utf-8") as f:
        json.dump(results, f, ensure_ascii=False, indent=2)
    print("\nwrote asr_eval_results.json")

    best = min(results, key=lambda x: x["overall_wer"])
    worst = sorted(best["rows"], key=lambda r: -r["wer"])[:5]
    print(f"\nworst 5 for {best['model']}:")
    for r in worst:
        print(f"\n  {r['key']}  wer={r['wer']:.3f}")
        print(f"    truth: {r['ref']}")
        print(f"    heard: {r['hyp']}")
