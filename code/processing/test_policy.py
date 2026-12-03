"""Behavioral checks against accepted workshop examples; no NAS access."""
import importlib.util
from pathlib import Path
import sys
import unittest

spec = importlib.util.spec_from_file_location('candidate_policy', Path(__file__).resolve().with_name('policy.py'))
policy = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = policy
spec.loader.exec_module(policy)
Request = policy.QueuedRequest


def request(name, lane, order, priority=2, continuation=False, age=None):
    return Request(name, 'chain-' + name, lane, order, age or order, priority, continuation)


class QueueBehavior(unittest.TestCase):
    def choose(self, requests, **overrides):
        options = dict(workspace_open={'nps': True, 'cno': True, 'other': True},
                       occupied=set(), held_chains=set(), max_executions=2)
        options.update(overrides)
        return policy.select_next(requests, **options)

    def test_later_urgent_request_cannot_overtake_same_lane(self):
        old = request('old', 'nps', 1, 3)
        urgent = request('urgent', 'nps', 2, 1)
        self.assertEqual(self.choose([urgent, old]), old)

    def test_priority_across_heads_then_oldest_equal_priority(self):
        low = request('low', 'nps', 1, 3)
        first = request('first', 'cno', 2, 1)
        second = request('second', 'other', 3, 1)
        self.assertEqual(self.choose([second, low, first]), first)

    def test_ready_continuation_beats_urgent_new_chain(self):
        continuing = request('continue', 'cno', 5, 3, True, 1)
        self.assertEqual(self.choose([request('new', 'nps', 2, 1), continuing]), continuing)

    def test_oldest_chain_wins_between_ready_continuations(self):
        older_chain = request('older', 'cno', 7, 3, True, 1)
        younger_chain = request('younger', 'nps', 5, 1, True, 3)
        self.assertEqual(self.choose([younger_chain, older_chain]), older_chain)

    def test_continuation_cannot_jump_over_its_lane_head(self):
        head = request('head', 'cno', 2, 3)
        child = request('child', 'cno', 4, 1, True, 1)
        self.assertEqual(self.choose([child, head]), head)

    def test_held_head_parks_lane_but_other_lane_proceeds(self):
        blocked = request('blocked', 'nps', 1, 1)
        next_in_lane = request('waiting', 'nps', 2, 1)
        independent = request('free', 'cno', 3, 3)
        self.assertEqual(self.choose([blocked, next_in_lane, independent],
                                    held_chains={'chain-blocked'}), independent)

    def test_closed_or_unknown_workspace_does_not_dispatch(self):
        self.assertIsNone(self.choose([request('x', 'nps', 1)], workspace_open={}))
        self.assertIsNone(self.choose([request('x', 'nps', 1)], workspace_open={'nps': False}))

    def test_uncertain_execution_still_consumes_capacity(self):
        available = [request('x', 'cno', 1)]
        self.assertIsNone(self.choose(available, occupied={'nps'}, max_executions=1))
        self.assertEqual(self.choose(available, occupied={'nps'}, max_executions=2), available[0])

    def test_occupied_workspace_never_gets_second_request(self):
        self.assertIsNone(self.choose([request('x', 'nps', 1)], occupied={'nps'}))

    def test_pause_and_foreground_stop_normal_dispatch(self):
        queued = [request('x', 'nps', 1)]
        self.assertIsNone(self.choose(queued, paused=True))
        self.assertIsNone(self.choose(queued, foreground_active=True))
        self.assertEqual(self.choose(queued), queued[0])

    def test_duplicate_snapshot_is_rejected_not_arbitrarily_selected(self):
        item = request('x', 'nps', 1)
        with self.assertRaises(ValueError):
            self.choose([item, item])

    def test_first_version_rejects_bool_or_unapproved_priorities(self):
        for value in (True, 0, 4, 1.0):
            with self.assertRaises(ValueError):
                request('x', 'nps', 1, value)


class TimingBehavior(unittest.TestCase):
    def test_execution_deadline_starts_at_dispatch_and_is_strict(self):
        timing = policy.Timing(100, 10, 2)
        self.assertFalse(timing.completion_expired(109.999))
        self.assertTrue(timing.completion_expired(110))

    def test_foreground_expiry_does_not_expire_execution(self):
        timing = policy.Timing(100, 10, 2)
        self.assertFalse(timing.foreground_blocks(102))
        self.assertFalse(timing.completion_expired(102))

    def test_allowance_edit_uses_original_start_and_invalidates_old_timer(self):
        timing = policy.Timing(100, 10, 8)
        changed = timing.change_foreground_allowance(3)
        self.assertFalse(changed.foreground_blocks(105))
        self.assertEqual(changed.completion_due, 110)
        self.assertFalse(changed.current_foreground_timer(timing.foreground_generation))
        self.assertTrue(changed.current_foreground_timer(changed.foreground_generation))

    def test_turning_off_releases_attention_without_extending_completion(self):
        released = policy.Timing(100, 10, 8).release_foreground()
        self.assertFalse(released.foreground_blocks(101))
        self.assertEqual(released.completion_due, 110)

    def test_timely_received_receipt_is_not_late_due_to_later_processing(self):
        timing = policy.Timing(100, 10, 2)
        self.assertTrue(timing.completion_expired(115))
        self.assertFalse(timing.receipt_is_late(109))
        self.assertTrue(timing.receipt_is_late(110))

    def test_invalid_times_do_not_disable_deadlines_silently(self):
        for value in (float('nan'), float('inf'), True, -1):
            with self.assertRaises(ValueError):
                policy.Timing(100, value, 2)
        with self.assertRaises(ValueError):
            policy.Timing(100, 10, 2).receipt_is_late(99)


if __name__ == '__main__':
    unittest.main()
