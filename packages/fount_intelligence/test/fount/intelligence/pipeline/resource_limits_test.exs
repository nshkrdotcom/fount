defmodule Fount.Intelligence.Pipeline.ResourceLimitsTest do
  use ExUnit.Case, async: true

  alias Fount.Intelligence.Pipeline.ResourceLimits

  describe "ResourceLimits struct and validation" do
    test "defaults provide sensible bounds" do
      limits = ResourceLimits.new()
      assert limits.max_cost == 0.15
      assert limits.max_pack_size > 0
      assert limits.max_context_bytes > 0
      assert limits.max_context_tokens > 0
      assert limits.max_pair_proposals > 0
      assert limits.max_candidates_per_batch > 0
      assert limits.max_retries >= 0
      assert limits.max_concurrency > 0
      assert limits.timeout_ms > 0
    end

    test "custom limits override defaults cleanly" do
      limits =
        ResourceLimits.new(
          max_cost: 0.50,
          max_pack_size: 8,
          max_context_bytes: 32_000,
          max_context_tokens: 8_000,
          max_pair_proposals: 100,
          max_candidates_per_batch: 16,
          max_retries: 2,
          max_concurrency: 4,
          timeout_ms: 15_000
        )

      assert limits.max_cost == 0.50
      assert limits.max_pack_size == 8
      assert limits.max_context_bytes == 32_000
      assert limits.max_context_tokens == 8_000
      assert limits.max_pair_proposals == 100
      assert limits.max_candidates_per_batch == 16
      assert limits.max_retries == 2
      assert limits.max_concurrency == 4
      assert limits.timeout_ms == 15_000
    end

    test "validates negative and invalid limits" do
      assert {:error, :invalid_max_cost} = ResourceLimits.validate(%{max_cost: -0.1})
      assert {:error, :invalid_max_concurrency} = ResourceLimits.validate(%{max_concurrency: 0})
      assert {:error, :invalid_max_pack_size} = ResourceLimits.validate(%{max_pack_size: 0})

      assert {:error, :invalid_max_context_bytes} =
               ResourceLimits.validate(%{max_context_bytes: -1})

      assert {:error, :invalid_max_context_tokens} =
               ResourceLimits.validate(%{max_context_tokens: 0})
    end

    test "constructor raises on invalid limits" do
      assert_raise ArgumentError, ~r/Invalid resource limits/, fn ->
        ResourceLimits.new(max_context_bytes: -1)
      end

      assert_raise ArgumentError, ~r/Invalid resource limits/, fn ->
        ResourceLimits.new(max_cost: -0.5)
      end
    end
  end

  describe "Enforcement & Partitioning" do
    test "apply_candidate_limit partitions candidates when limit is exceeded" do
      limits = ResourceLimits.new(max_candidates_per_batch: 3)

      candidates = [
        %{id: "c1", text: "A"},
        %{id: "c2", text: "B"},
        %{id: "c3", text: "C"},
        %{id: "c4", text: "D"},
        %{id: "c5", text: "E"}
      ]

      {evaluated, unassessed} = ResourceLimits.apply_candidate_limit(candidates, limits)
      assert length(evaluated) == 3
      assert length(unassessed) == 2
      assert Enum.all?(unassessed, &(&1.unassessed_reason == :candidate_limit_exceeded))
    end

    test "apply_pair_limit partitions pairs when proposal cap is exceeded" do
      limits = ResourceLimits.new(max_pair_proposals: 2)

      pairs = [
        %{id: "p1"},
        %{id: "p2"},
        %{id: "p3"}
      ]

      {evaluated, unassessed} = ResourceLimits.apply_pair_limit(pairs, limits)
      assert length(evaluated) == 2
      assert length(unassessed) == 1
      assert hd(unassessed).unassessed_reason == :pair_proposal_limit_exceeded
    end
  end

  describe "Honest Accounting & Truth in Coverage" do
    test "accounting satisfies total == accepted + excluded + unresolved + unassessed" do
      inventory = %{
        accepted: ["c1", "c2"],
        excluded: ["c3"],
        unresolved: ["c4"],
        unassessed: ["c5", "c6"]
      }

      stats = ResourceLimits.accounting(inventory)
      assert stats.total == 6
      assert stats.accepted_count == 2
      assert stats.excluded_count == 1
      assert stats.unresolved_count == 1
      assert stats.unassessed_count == 2
      assert stats.disjoint? == true
      assert stats.exhaustive? == true

      assert stats.total ==
               stats.accepted_count + stats.excluded_count + stats.unresolved_count +
                 stats.unassessed_count
    end

    test "accounting detects overlapping non-disjoint buckets" do
      # Candidate "a" appears in both accepted and excluded
      buckets = %{
        accepted: ["a"],
        excluded: ["a"]
      }

      stats = ResourceLimits.accounting(buckets, ["a", "b"])
      assert stats.total == 2
      assert stats.disjoint? == false
      assert stats.exhaustive? == false
      assert length(stats.intersections) == 1

      # False coverage when buckets overlap
      refute ResourceLimits.coverage_complete?(stats)
    end

    test "accounting detects missing unassessed inventory items" do
      # Declared 3 items, but only 2 accounted for
      buckets = %{
        accepted: ["a"],
        excluded: ["b"]
      }

      stats = ResourceLimits.accounting(buckets, ["a", "b", "c"])
      assert stats.total == 3
      assert stats.exhaustive? == false
      refute ResourceLimits.coverage_complete?(stats)
    end

    test "coverage_complete? on accounting output correctly marks unassessed as incomplete" do
      stats = ResourceLimits.accounting(%{unassessed: ["a"]})
      refute ResourceLimits.coverage_complete?(stats)
    end

    test "coverage_complete? returns true only when unassessed, unresolved, and conflicts are empty" do
      assert ResourceLimits.coverage_complete?(%{unassessed: [], unresolved: [], conflicts: []}) ==
               true

      assert ResourceLimits.coverage_complete?(%{unassessed: ["item"], unresolved: []}) == false
      assert ResourceLimits.coverage_complete?(%{unassessed: [], unresolved: ["item"]}) == false

      assert ResourceLimits.coverage_complete?(%{
               unassessed: [],
               unresolved: [],
               conflicts: ["c"]
             }) == false
    end
  end
end
