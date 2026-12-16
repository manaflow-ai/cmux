#!/usr/bin/env python3
"""Executable design for one atomic NIGHTLY pointer transition. No storage or I/O.

The existing decide_pointer_move selector and release checks own candidate
eligibility. This models committing an already admitted immutable feed index.
The store must compare and update one authoritative channel record atomically.
A separate lease read followed by a feed write cannot implement this contract.
"""
from __future__ import annotations

from dataclasses import dataclass, replace
import unittest


@dataclass(frozen=True)
class Grant:
    channel: str
    owner: str
    generation: int  # increases on every acquisition, including by the same owner


@dataclass(frozen=True)
class Channel:
    grant: Grant
    expires_at: int
    revision: int
    index_digest: str


@dataclass(frozen=True)
class Advance:
    grant: Grant
    expected_revision: int
    index_digest: str


def advance(current: Channel, request: Advance, *, now: int) -> Channel | None:
    """Return the replacement record, or None for no write.

    The transaction supplies current and now. The request stays fixed across
    retries. Only the pointer revision changes on publication. A heartbeat
    changes the deadline without granting a new generation.
    """
    if current.grant != request.grant or now >= current.expires_at:
        return None
    if current.revision != request.expected_revision or current.index_digest == request.index_digest:
        return None
    return replace(current, revision=current.revision + 1, index_digest=request.index_digest)


class PublicationTransitionTests(unittest.TestCase):
    def setUp(self):
        self.grant = Grant("nightly-next", "run-42", generation=7)
        self.current = Channel(self.grant, expires_at=100, revision=12, index_digest="a" * 64)
        self.request = Advance(self.grant, expected_revision=12, index_digest="b" * 64)

    def test_current_holder_advances_once_and_preserves_lease(self):
        updated = advance(self.current, self.request, now=99)
        self.assertEqual(updated, Channel(self.grant, expires_at=100, revision=13, index_digest="b" * 64))
        self.assertIsNone(advance(updated, self.request, now=99))

    def test_renewal_keeps_the_grant_and_uses_the_current_deadline(self):
        renewed = replace(self.current, expires_at=120)
        self.assertEqual(advance(renewed, self.request, now=101),
                         replace(renewed, revision=13, index_digest="b" * 64))

    def test_only_the_current_channel_owner_and_generation_may_advance(self):
        for grant in (replace(self.grant, channel="another-channel"),
                      replace(self.grant, owner="run-41"),
                      replace(self.grant, generation=6)):
            with self.subTest(grant=grant):
                self.assertIsNone(advance(self.current, replace(self.request, grant=grant), now=99))

    def test_expiry_is_exclusive(self):
        for now in (100, 101):
            with self.subTest(now=now):
                self.assertIsNone(advance(self.current, self.request, now=now))

    def test_previous_revision_cannot_advance_even_if_the_digest_matches_again(self):
        newer = replace(self.current, revision=14)
        self.assertIsNone(advance(newer, self.request, now=99))

    def test_same_index_does_not_consume_a_revision(self):
        unchanged = replace(self.request, index_digest=self.current.index_digest)
        self.assertIsNone(advance(self.current, unchanged, now=99))


if __name__ == "__main__":
    unittest.main()
