"""Train a synthetic transfer sequence classifier and export integer reference cases."""

import argparse
import json
import struct
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
SCALE = 1024
FEATURES = 10
WIDTH = 8
CHAINS = (84532, 11155111, 1301)
CATEGORIES = (
    "usual", "busy_known", "large_known", "new_benign", "multi_chain",
    "burst", "mixed", "slow", "sparse",
)
ATTACK = CATEGORIES[5:]


def replay(sequence):
    """Steps are (chain index, height, log index, recipient, token, raw amount)."""
    history = [[], [], []]
    chains = []
    for chain, height, _, recipient, token, amount in sequence:
        prior = history[chain]
        order = min(amount.bit_length() - 1, 64)
        same_token = next((p for p in prior if token == p[2]), None)
        recent = [p for p in prior if height - p[0] <= 12]
        gap = height - prior[0][0] if prior else 12
        changes = sum(a[1] != b[1] for a, b in zip(recent, recent[1:]))
        yield [
            order * SCALE // 64,
            min(16, max(0, order - same_token[3])) * SCALE // 16 if same_token else 0,
            SCALE * bool(prior and recipient == prior[0][1]),
            SCALE * all(recipient != p[1] for p in prior),
            SCALE * (same_token is None),
            max(0, 12 - gap) * SCALE // 12,
            len(recent) * SCALE // 4,
            SCALE * bool(prior and token != prior[0][2]),
            changes * SCALE // 3,
            sum(c != chain for c in chains) * SCALE // 4,
        ]
        history[chain] = [(height, recipient, token, order), *prior[:3]]
        chains = [chain, *chains[:3]]


def episode(rng, category):
    steps = []
    heights = [100, 1000, 500]
    home = int(rng.integers(0, 3))
    typical = int(rng.integers(6, 34))
    warmup = int(rng.integers(4, 9))

    def append(chain, gap, recipient, token, order):
        heights[chain] += gap
        steps.append((chain, heights[chain], len(steps), recipient, token, 1 << min(78, max(0, order))))

    for _ in range(warmup):
        c = home if rng.random() < 0.91 else (home + 1) % 3
        append(c, int(rng.integers(2, 46)), int(rng.integers(1, 4)), int(rng.integers(1, 3)),
               typical + int(rng.integers(-3, 4)))

    for i in range(int(rng.integers(4, 9))):
        gap, recipient, token, order = (
            int(rng.integers(4, 49)), int(rng.integers(1, 4)),
            int(rng.integers(1, 3)), typical + int(rng.integers(-3, 4)),
        )
        chain = home
        if category == "busy_known":
            gap = int(rng.integers(0, 5))
        elif category == "large_known":
            order += int(rng.integers(14, 32))
        elif category == "new_benign":
            recipient = 10 + i if i < 2 else recipient
            token = 3 if i < 2 and rng.random() < 0.5 else token
            order += int(rng.integers(0, 12))
        elif category == "multi_chain":
            chain = (home + i) % 3
            gap = int(rng.integers(0, 18))
            if rng.random() < 0.35:
                recipient = 10 + i
        elif category in ("burst", "mixed", "slow", "sparse"):
            if category == "burst":
                gap, recipient, token = int(rng.integers(0, 3)), 100 + i, 1 + i % 3
                order += int(rng.integers(17, 33))
            elif category == "mixed":
                chain = (home + int(rng.integers(0, 3))) % 3
                gap, recipient, token = int(rng.integers(0, 9)), 100 + i, 1 + i % 3
                order += int(rng.integers(12, 27))
            elif category == "slow":
                gap, order = int(rng.integers(9, 48)), order + int(rng.integers(3, 18))
                recipient = 100 + i if rng.random() < 0.6 else recipient
            else:
                gap = int(rng.integers(1, 15))
                recipient = 100 + i if rng.random() < 0.5 else recipient
                token = 3 if rng.random() < 0.5 else token
                order += int(rng.integers(5, 21))
        append(chain, gap, recipient, token, order)
    return steps, warmup


def dataset(seed, count):
    rng = np.random.default_rng(seed)
    episodes = []
    for category in CATEGORIES:
        for _ in range(count):
            steps, warmup = episode(rng, category)
            x = np.asarray(list(replay(steps)), dtype=np.int64)
            y = np.arange(len(steps)) >= warmup if category in ATTACK else np.zeros(len(steps), dtype=bool)
            episodes.append((category, x, y))
    return episodes


def train(episodes):
    rng = np.random.default_rng(931)
    x = np.concatenate([x for _, x, _ in episodes]) / SCALE
    y = np.concatenate([y for _, _, y in episodes]).astype(float)
    w1 = rng.normal(0, 0.4, size=(FEATURES, WIDTH))
    b1 = np.full(WIDTH, 0.1)
    w2 = rng.normal(0, 0.3, size=WIDTH)
    b2 = np.zeros(1)
    params = (w1, b1, w2, b2)
    means = [np.zeros_like(p) for p in params]
    squares = [np.zeros_like(p) for p in params]
    step = 0
    for _ in range(140):
        permutation = rng.permutation(len(y))
        for start in range(0, len(y), 256):
            idx = permutation[start:start + 256]
            batch = x[idx]
            pre = batch @ w1 + b1
            hidden = np.maximum(pre, 0)
            logits = hidden @ w2 + b2
            error = (1 / (1 + np.exp(-np.clip(logits, -45, 45))) - y[idx]) / len(idx)
            delta = error[:, None] * w2 * (pre > 0)
            grads = (batch.T @ delta, delta.sum(0), hidden.T @ error, np.array([error.sum()]))
            step += 1
            for p, m, v, g in zip(params, means, squares, grads):
                m[:] = 0.9 * m + 0.1 * g
                v[:] = 0.999 * v + 0.001 * g * g
                p -= 0.008 * (m / (1 - 0.9 ** step)) / (np.sqrt(v / (1 - 0.999 ** step)) + 1e-8)
                np.clip(p, -16, 16, out=p)
    return params


def trunc(value, denominator):
    return np.where(value < 0, -((-value) // denominator), value // denominator)


def fixed_infer(params, x):
    w1, b1, w2, b2 = params
    hidden = np.maximum(trunc(x @ w1 + b1 * SCALE, SCALE), 0)
    score = trunc(hidden * w2, SCALE).sum(axis=-1) + b2[0]
    products = ((hidden > 0) * w2) @ w1.T
    contributions = trunc(products * x, SCALE * SCALE)
    return score, score - contributions.sum(axis=-1), contributions


def floating(params, x):
    w1, b1, w2, b2 = params
    return np.maximum(x / SCALE @ w1 + b1, 0) @ w2 + b2[0]


def decisions(episodes, params):
    return [(category, fixed_infer(params, x)[0], y) for category, x, y in episodes]


def rates(scored, cut):
    false = missed = normal = attacks = early = 0
    by_category = {c: {"sequences": 0, "detected": 0} for c in CATEGORIES}
    for category, score, mask in scored:
        flags = score >= cut
        by_category[category]["sequences"] += 1
        if category in ATTACK:
            attacks += 1
            triggered = bool(flags[mask].any())
            missed += not triggered
            early += bool(flags[~mask].any())
        else:
            normal += 1
            triggered = bool(flags.any())
            false += triggered
        by_category[category]["detected"] += triggered
    return {
        "normal_sequences": normal, "false_positive_sequences": false, "attack_sequences": attacks,
        "missed_attack_sequences": missed, "attack_sequences_with_early_alert": early, "by_category": by_category,
    }


def pack(params, version, cut):
    w1, b1, w2, b2 = params
    header = struct.pack(">IBhh", version, len(b1), cut, b2[0])
    return header + b"".join(
        struct.pack(">12h", b1[i], *w1[:, i], w2[i]) for i in range(len(b1))
    )


def word_blob(values):
    return "0x" + b"".join((int(v) % (1 << 256)).to_bytes(32, "big") for v in values).hex()


def write_json(path, data):
    path.write_text(json.dumps(data, indent=2) + "\n")


def fixtures(params, integer, cut, test):
    rng = np.random.default_rng(891)
    all_x = np.concatenate([x for _, x, _ in test])
    values = [*all_x[rng.choice(len(all_x), 28, replace=False)], np.zeros(FEATURES, dtype=np.int64),
              np.full(FEATURES, SCALE), *rng.integers(0, SCALE + 1, size=(10, FEATURES))]
    cases = []
    for x in values:
        score, baseline, contributions = fixed_infer(integer, x)
        float_scaled = round(float(floating(params, x)) * SCALE)
        cases.append(word_blob([*x, score, float_scaled, baseline, *contributions]))

    warmup = [(0, block, i, r, t, amount) for i, (block, r, t, amount) in enumerate([
        (100, 101, 201, 128), (116, 102, 202, 256), (131, 101, 201, 64), (146, 102, 202, 128),
    ])]
    benign = warmup + [(0, 153 + i, i + 4, 101 + i % 2, 201 + i % 2, 1 << (6 + i % 3)) for i in range(5)]
    stolen = warmup + [(0, 147 + i, i + 4, 1001 + i, 201 + i % 2, 1 << (32 + i % 4)) for i in range(6)]
    cross = warmup + [(i % 3, 147 + i, i + 4, 1001 + i, 201 + i % 2, 1 << (32 + i % 4)) for i in range(9)]

    encoded = {"vectors": cases}
    for name, sequence in (("benign", benign), ("stolen", stolen), ("cross", cross)):
        encoded[name] = []
        for step, x in zip(sequence, replay(sequence)):
            score, baseline, contributions = fixed_infer(integer, np.asarray(x))
            encoded[name].append(word_blob([*step, *x, score, score >= cut, baseline, *contributions]))
    write_json(ROOT / "test/fixtures/reference.json", encoded)
    return np.asarray(values)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", type=int, default=1)
    parser.add_argument("--output", type=Path, help="Export a model without modifying the release fixtures")
    args = parser.parse_args()
    if not 1 <= args.version < 2 ** 32 or (args.version != 1 and args.output is None):
        parser.error("Version must be a positive uint32. Exports above version 1 require --output.")
    training = dataset(4201, 140)
    validation = dataset(4202, 60)
    test = dataset(4203, 100)
    params = train(training)
    integer = tuple(np.rint(p * SCALE).astype(np.int64) for p in params)
    validation_scored = decisions(validation, integer)
    # Prefer the lowest number of missed attack sequences at a 2% normal-sequence
    # false alert budget. Ties favor fewer false alerts, then the higher threshold.
    candidates = []
    for cut in range(-2048, 6145, 32):
        observed = rates(validation_scored, cut)
        if observed["false_positive_sequences"] * 50 <= observed["normal_sequences"]:
            candidates.append((observed["missed_attack_sequences"], observed["false_positive_sequences"], -cut))
    cut = -min(candidates)[2]
    blob = pack(integer, args.version, cut)
    write_json(args.output or ROOT / "config/model.json", {
        "packed": "0x" + blob.hex(), "version": args.version, "width": WIDTH, "scale": SCALE, "threshold": cut,
    })
    if args.output is not None:
        return
    examples = fixtures(params, integer, cut, test)
    test_x = np.concatenate([x for _, x, _ in test])
    all_x = np.concatenate((examples, test_x))
    float_scaled = floating(params, all_x) * SCALE
    error = np.abs(fixed_infer(integer, all_x)[0] - float_scaled)
    write_json(ROOT / "model/evaluation.json", {
        "sequence_counts": {"train": len(training), "validation": len(validation), "held_out": len(test)},
        "validation": rates(validation_scored, cut),
        "held_out": rates(decisions(test, integer), cut),
        "float_comparison_count": len(error),
        "max_float_error_fixed_units": float(error.max()),
        "vector_count": len(examples),
    })


if __name__ == "__main__":
    main()
