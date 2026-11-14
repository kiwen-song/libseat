import base64
import io
import unittest
from datetime import datetime, timedelta, timezone

from solver import Budget, DeadlineExceeded, InputError, assign_targets, decode_image


def candidate(x, votes):
    return {"box": (x, 0, x + 10, 10), "votes": votes}


class AssignmentTests(unittest.TestCase):
    def test_single_and_prompt_order(self):
        values = [candidate(0, {"地": 9}), candidate(20, {"上": 10}), candidate(40, {"年": 8})]
        self.assertEqual(assign_targets(["上"], values), [{"x": 25, "y": 5}])
        self.assertEqual(assign_targets(["上", "地"], values), [{"x": 25, "y": 5}, {"x": 5, "y": 5}])
        self.assertEqual(assign_targets(["年", "上", "地"], values), [{"x": 45, "y": 5}, {"x": 25, "y": 5}, {"x": 5, "y": 5}])

    def test_global_assignment_avoids_greedy_reuse(self):
        values = [candidate(0, {"上": 10, "年": 9}), candidate(20, {"上": 8})]
        self.assertEqual(assign_targets(["上", "年"], values), [{"x": 25, "y": 5}, {"x": 5, "y": 5}])

    def test_ambiguous_low_votes_and_repeated_word_abstain(self):
        self.assertIsNone(assign_targets(["上"], [candidate(0, {"上": 4}), candidate(20, {"上": 4})]))
        self.assertIsNone(assign_targets(["上"], [candidate(0, {"上": 3})]))
        self.assertIsNone(assign_targets(["上", "上"], [candidate(0, {"上": 8}), candidate(20, {"上": 9})]))
        self.assertIsNone(assign_targets(["上", "年"], [candidate(0, {"上": 8, "年": 9})]))

    def test_duplicate_center_rejected(self):
        self.assertIsNone(assign_targets(["上", "年"], [candidate(0, {"上": 8}), candidate(0, {"年": 9})]))

    def test_bad_base64_and_image_limits(self):
        for value in ("bad$", "a" * 700001, "data:image/svg+xml;base64,AA==", base64.b64encode(b"not an image").decode()):
            with self.assertRaises(InputError):
                decode_image(value)
        from PIL import Image
        stream = io.BytesIO()
        Image.new("RGB", (2049, 1)).save(stream, format="PNG")
        with self.assertRaises(InputError):
            decode_image(base64.b64encode(stream.getvalue()).decode())

    def test_deadline_requires_timezone_and_bounds(self):
        for value in ("bad", "2026-11-06T08:00:00", (datetime.now(timezone.utc) + timedelta(minutes=1)).isoformat()):
            with self.assertRaises(InputError):
                Budget(value)
        budget = Budget((datetime.now(timezone.utc) + timedelta(seconds=5)).isoformat())
        budget.end = 0
        with self.assertRaises(DeadlineExceeded):
            budget.check()


if __name__ == "__main__":
    unittest.main()
