"""Pure first-version queue/timer decisions. No persistence or execution authority.

The caller supplies one consistent ledger snapshot. Production dispatch must
revalidate and reserve the selected head transactionally before any launch.
Compatible syntax: Python 3.8+. Priorities accepted at the boundary are 1..3;
the ordering algorithm compares numbers instead of branching on each level.
"""
from dataclasses import dataclass
from typing import Mapping, Optional, Sequence, Set
import math


def integer(value, name, minimum=0):
    if type(value) is not int or value < minimum:
        raise ValueError(name + ' must be an integer >= ' + str(minimum))


def duration(value, name, positive=False):
    if type(value) not in (int, float) or not math.isfinite(value):
        raise ValueError(name + ' must be finite numeric seconds')
    if value < 0 or (positive and value == 0):
        raise ValueError(name + ' is outside its allowed range')


@dataclass(frozen=True)
class QueuedRequest:
    request_id: str
    chain_id: str
    workspace: str
    enqueue_sequence: int
    chain_sequence: int
    priority: int
    continuation: bool = False

    def __post_init__(self):
        for name in ('request_id', 'chain_id', 'workspace'):
            value = getattr(self, name)
            if not isinstance(value, str) or not value:
                raise ValueError(name + ' must be nonempty text')
        integer(self.enqueue_sequence, 'enqueue_sequence', 1)
        integer(self.chain_sequence, 'chain_sequence', 1)
        integer(self.priority, 'priority', 1)
        if self.priority not in (1, 2, 3):
            raise ValueError('First-version priority must be 1, 2 or 3')
        if type(self.continuation) is not bool:
            raise ValueError('continuation must be boolean')


def dispatch_key(request):
    """Precedence applies across eligible heads only, never within a lane."""
    if request.continuation:
        return (0, request.chain_sequence, request.enqueue_sequence, request.request_id)
    return (1, request.priority, request.enqueue_sequence, request.request_id)


def select_next(
    requests: Sequence[QueuedRequest],
    workspace_open: Mapping[str, bool],
    occupied: Set[str],
    held_chains: Set[str],
    max_executions: int,
    paused: bool = False,
    foreground_active: bool = False,
) -> Optional[QueuedRequest]:
    """Choose one request; do not change the supplied snapshot.

    `occupied` includes unconfirmed/unknown executions, even in a closed CNS.
    Missing workspace status is not permission to execute. A held lane head
    blocks overtaking in that lane, but not independent eligible workspaces.
    Controls/receipts are outside this function and are never queued here.
    """
    integer(max_executions, 'max_executions', 1)
    if type(paused) is not bool or type(foreground_active) is not bool:
        raise ValueError('Dispatch gates must be boolean')
    if any(type(value) is not bool for value in workspace_open.values()):
        raise ValueError('Workspace states must be boolean')
    ids, sequences, heads = set(), set(), {}
    for request in requests:
        if request.request_id in ids or request.enqueue_sequence in sequences:
            raise ValueError('Duplicate request identity or enqueue sequence in snapshot')
        ids.add(request.request_id)
        sequences.add(request.enqueue_sequence)
        previous = heads.get(request.workspace)
        if previous is None or request.enqueue_sequence < previous.enqueue_sequence:
            heads[request.workspace] = request
    if paused or foreground_active or len(occupied) >= max_executions:
        return None
    eligible = [r for r in heads.values()
                if workspace_open.get(r.workspace, False)
                and r.workspace not in occupied and r.chain_id not in held_chains]
    return min(eligible, key=dispatch_key) if eligible else None


@dataclass(frozen=True)
class Timing:
    """One dispatched attempt's in-process monotonic deadlines.

    Never reconstruct this object to resume an uncertain execution after a
    restart. The durable layer must hold that attempt for review instead.
    """
    dispatched_at: float
    completion_allowance: float
    foreground_allowance: float
    foreground_enabled: bool = True
    foreground_generation: int = 0

    def __post_init__(self):
        duration(self.dispatched_at, 'dispatched_at')
        duration(self.completion_allowance, 'completion_allowance', positive=True)
        duration(self.foreground_allowance, 'foreground_allowance')
        integer(self.foreground_generation, 'foreground_generation')
        if type(self.foreground_enabled) is not bool:
            raise ValueError('foreground_enabled must be boolean')

    @property
    def completion_due(self):
        return self.dispatched_at + self.completion_allowance

    @property
    def foreground_due(self):
        return self.dispatched_at + self.foreground_allowance

    def completion_expired(self, now):
        duration(now, 'now')
        return now >= self.completion_due

    def receipt_is_late(self, received_at):
        duration(received_at, 'received_at')
        if received_at < self.dispatched_at:
            raise ValueError('Receipt cannot precede its dispatch')
        return received_at >= self.completion_due

    def foreground_blocks(self, now):
        duration(now, 'now')
        return self.foreground_enabled and now < self.foreground_due

    def change_foreground_allowance(self, allowance):
        return Timing(self.dispatched_at, self.completion_allowance, allowance,
                      self.foreground_enabled, self.foreground_generation + 1)

    def release_foreground(self):
        return Timing(self.dispatched_at, self.completion_allowance,
                      self.foreground_allowance, False, self.foreground_generation + 1)

    def current_foreground_timer(self, generation):
        integer(generation, 'generation')
        return generation == self.foreground_generation
