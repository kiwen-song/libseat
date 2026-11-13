"""Local, reusable CAPTCHA models. This module never calls the school.

Transformation votes are correlated evidence, not calibrated probabilities.
There are no expected labels, sample filenames, or fixed target coordinates in
the production selection algorithm.
"""

import base64
import binascii
import io
import itertools
import re
import time
from datetime import datetime, timezone

MAX_IMAGE_BYTES = 512 * 1024
MAX_PIXELS = 1024 * 1024
MODEL_VERSION = "ddddocr-1.6.1-dual-det-v1"


class InputError(ValueError):
    pass


class DeadlineExceeded(Exception):
    pass


class Budget:
    def __init__(self, deadline):
        try:
            when = datetime.fromisoformat(deadline.replace("Z", "+00:00"))
            if when.tzinfo is None:
                raise ValueError()
            left = (when - datetime.now(timezone.utc)).total_seconds()
        except (ValueError, AttributeError, TypeError) as exc:
            raise InputError("invalid_deadline") from exc
        if left > 30 or left <= 0:
            raise InputError("deadline_out_of_range")
        self.end = time.monotonic() + left

    def check(self):
        if time.monotonic() >= self.end:
            raise DeadlineExceeded()


def decode_image(value):
    from PIL import Image, UnidentifiedImageError

    if not isinstance(value, str) or len(value) > 700000:
        raise InputError("image_too_large")
    if value.startswith("data:"):
        if not value.startswith(("data:image/png;base64,", "data:image/jpeg;base64,")):
            raise InputError("invalid_image_type")
        value = value.split(",", 1)[1]
    try:
        data = base64.b64decode(value, validate=True)
    except (ValueError, binascii.Error) as exc:
        raise InputError("invalid_base64") from exc
    if not data or len(data) > MAX_IMAGE_BYTES:
        raise InputError("image_too_large")
    try:
        with Image.open(io.BytesIO(data)) as image:
            if image.format not in ("PNG", "JPEG") or getattr(image, "n_frames", 1) != 1:
                raise InputError("invalid_image_type")
            if image.width > 2048 or image.height > 2048 or image.width * image.height > MAX_PIXELS:
                raise InputError("image_dimensions_exceeded")
            image.load()
            return image.convert("RGB"), data
    except (UnidentifiedImageError, OSError, Image.DecompressionBombError) as exc:
        raise InputError("invalid_image") from exc


def png(image):
    output = io.BytesIO()
    image.save(output, format="PNG")
    return output.getvalue()


def assign_targets(targets, candidates, min_votes=4, min_gap=3):
    """Find a unique ordered assignment, globally, using distinct candidates.

    candidates contain boxes and {character: transformation_vote_count} maps.
    A tied assignment or repeated indistinguishable target is abstained from.
    """
    if not 1 <= len(targets) <= 3 or len(candidates) < len(targets) or len(candidates) > 12:
        return None
    solutions = []
    for permutation in itertools.permutations(range(len(candidates)), len(targets)):
        votes = [candidates[index]["votes"].get(word, 0) for word, index in zip(targets, permutation)]
        if min(votes) >= min_votes:
            solutions.append((sum(votes), permutation))
    solutions.sort(key=lambda item: item[0], reverse=True)
    if not solutions or len(solutions) > 1 and solutions[0][0] - solutions[1][0] < min_gap:
        return None
    clicks = []
    for index in solutions[0][1]:
        x1, y1, x2, y2 = candidates[index]["box"]
        clicks.append({"x": (x1 + x2) // 2, "y": (y1 + y2) // 2})
    if len({(point["x"], point["y"]) for point in clicks}) != len(clicks):
        return None
    return clicks


def overlaps(a, b):
    left, top = max(a[0], b[0]), max(a[1], b[1])
    right, bottom = min(a[2], b[2]), min(a[3], b[3])
    intersection = max(0, right - left) * max(0, bottom - top)
    union = (a[2] - a[0]) * (a[3] - a[1]) + (b[2] - b[0]) * (b[3] - b[1]) - intersection
    return union > 0 and intersection / union >= 0.6


class Engine:
    def __init__(self, threads=2):
        import ddddocr
        import onnxruntime as ort

        original = ort.InferenceSession

        def session(*args, **kwargs):
            options = ort.SessionOptions()
            options.intra_op_num_threads = threads
            options.inter_op_num_threads = 1
            kwargs["sess_options"] = options
            return original(*args, **kwargs)

        # Initialization runs before the HTTP listener, so no other requests can
        # observe this temporary constructor override.
        ort.InferenceSession = session
        try:
            self.models = [ddddocr.DdddOcr(show_ad=False), ddddocr.DdddOcr(beta=True, show_ad=False)]
            self.detector = ddddocr.DdddOcr(det=True, ocr=False, show_ad=False)
        finally:
            ort.InferenceSession = original
        from PIL import Image
        warm = png(Image.new("RGB", (120, 40), "white"))
        for model in self.models:
            model.classification(warm)
        self.detector.detection(warm)
        self.ready = True

    def login(self, payload, budget):
        _, data = decode_image(payload["image_base64"])
        readings = []
        for model in self.models:
            budget.check()
            readings.append(model.classification(data).lower().strip())
        if readings[0] != readings[1] or not re.fullmatch(r"[a-z0-9]{4}", readings[0]):
            return {"status": "abstained", "reason": "login_models_disagree_or_invalid"}
        return {"status": "solved", "answer": readings[0], "reason": "dual_model_agreement"}

    def booking(self, payload, budget):
        import numpy as np
        from PIL import Image

        count = payload["required_count"]
        if type(count) is not int or not 1 <= count <= 3:
            raise InputError("invalid_required_count")
        image, _ = decode_image(payload["image_base64"])
        _, hint_data = decode_image(payload["hint_image_base64"])
        hints = []
        for model in self.models:
            budget.check()
            hints.append("".join(re.findall(r"[\u4e00-\u9fff]", model.classification(hint_data))))
        if hints[0] != hints[1] or len(hints[0]) != count:
            return {"status": "abstained", "reason": "hint_models_disagree_or_count_mismatch"}
        targets = list(hints[0])
        pixels = np.asarray(image).astype(np.int16)
        red, green, blue = pixels[:, :, 0], pixels[:, :, 1], pixels[:, :, 2]
        mask = (green < 110) & ((blue - green > 40) | (red - green > 40))
        clean = Image.fromarray(np.where(mask, 0, 255).astype(np.uint8)).convert("RGB")
        boxes = []
        # The filtered image preserves the old offline evidence; the original
        # image adds candidates when colored background filtering misses text.
        for variant in (clean, image):
            budget.check()
            for box in self.detector.detection(png(variant)):
                x1, y1, x2, y2 = map(int, box)
                box = (max(0, x1), max(0, y1), min(image.width, x2), min(image.height, y2))
                if box[2] - box[0] < 10 or box[3] - box[1] < 10:
                    continue
                if not any(overlaps(box, old) for old in boxes):
                    boxes.append(box)
        if len(boxes) > 12:
            return {"status": "abstained", "reason": "too_many_candidates"}
        candidates = []
        for box in boxes:
            x1, y1, x2, y2 = box
            padded = (max(0, x1 - 3), max(0, y1 - 3), min(image.width, x2 + 3), min(image.height, y2 + 3))
            votes = {}
            for variant in (image.crop(padded), clean.crop(padded)):
                for angle in (-30, -15, 0, 15, 30):
                    data = png(variant.rotate(angle, expand=True, fillcolor="white"))
                    for model in self.models:
                        budget.check()
                        reading = model.classification(data).strip()
                        if reading in targets:
                            votes[reading] = votes.get(reading, 0) + 1
            candidates.append({"box": box, "votes": votes})
        clicks = assign_targets(targets, candidates)
        if clicks is None:
            return {"status": "abstained", "reason": "weak_or_ambiguous_assignment"}
        return {"status": "solved", "clicks": clicks, "reason": "unique_ordered_assignment"}

    def solve(self, kind, payload):
        started = time.monotonic()
        budget = Budget(payload["deadline"])
        try:
            result = getattr(self, kind)(payload, budget)
            budget.check()
        except DeadlineExceeded:
            result = {"status": "abstained", "reason": "deadline_exceeded"}
        return {**result, "elapsed_ms": round((time.monotonic() - started) * 1000), "model_version": MODEL_VERSION}
