defmodule Fount.Intelligence.Pipelines.Identity do
  @moduledoc """
  Cross-Scene Identity, Alias & Character Relationship Matching Pipeline.

  Generates candidate alias pairs using token containment, honorific/prefix stripping,
  and Jaro-Winkler similarity. Verifies relationships using contextual System One question bundles, then performs constrained graph assembly to unify
  aliases and temporal versions without contradictory merges.
  """

  @behaviour Fount.Intelligence.Pipeline.StageHandler

  alias Fount.Intelligence.Pipeline.{Context, Definition, Stage}
  alias Fount.Intelligence.Pipelines.Questions

  @doc "Builds the Identity pipeline definition."
  @spec definition(keyword()) :: Definition.t()
  def definition(opts \\ []) do
    Definition.new!(
      id: :identity_pipeline,
      version: 2,
      name: "Screenplay Cross-Scene Identity & Alias Matching Pipeline",
      stages: [
        Stage.new!(
          id: :generate_pairs,
          type: :deterministic,
          handler: &__MODULE__.generate_pairs/3,
          config: Map.new(opts)
        ),
        Stage.new!(
          id: :verify_pairs,
          type: :system_one_pack,
          depends_on: [:generate_pairs],
          handler: __MODULE__,
          config: %{
            questions: Questions.Identity.prepared(),
            concurrency: Keyword.get(opts, :concurrency, 8),
            gating: %{act_threshold: 0.85, review_threshold: 0.65, margin: 0.20}
          }
        ),
        Stage.new!(
          id: :assemble_identities,
          type: :assembly,
          depends_on: [:generate_pairs, :verify_pairs],
          handler: &__MODULE__.assemble_identities/3
        )
      ]
    )
  end

  @impl Fount.Intelligence.Pipeline.StageHandler
  def execute(_context, _inputs, _config), do: {:ok, %{}}

  # ============================================================================
  # Stage 1: Generate Candidate Identity Pairs
  # ============================================================================

  @doc "Generates candidate character pairs for identity and alias resolution."
  def generate_pairs(context, inputs, _config) do
    {characters, occurrences} = extract_characters_and_occurrences(context, inputs)

    # Build scene co-occurrence map: MapSet of {char_a, char_b} that speak in the same scene
    with :ok <- validate_identity_bindings(characters, occurrences) do
      co_occurrences = build_co_occurrence_set(occurrences, characters)
      limits = Context.resource_limits(context)
      pairs = proposal_stream(characters, co_occurrences)

      {evaluated, deferred, total} = capped_proposals(pairs, limits.max_pair_proposals)

      {:ok,
       %{
         characters: characters,
         occurrences: occurrences,
         pairs: Enum.reverse(evaluated),
         unassessed_pairs: Enum.reverse(deferred),
         unassessed_pairs_count: total - length(evaluated),
         total_pairs: total,
         evaluated_pairs_count: length(evaluated),
         proposal_inventory: %{
           "strategy" => "identity_proposals_v1",
           "characters" =>
             Enum.map(
               characters,
               &%{"entity_id" => &1.entity_id, "display_name" => &1.display_name}
             ),
           "selected_count" => length(evaluated)
         },
         co_occurrences: co_occurrences
       }}
    end
  end

  @doc "Lazily reconstructs every deferred pair ID from a retained proposal inventory."
  def deferred_pair_ids(%{
        "strategy" => "identity_proposals_v1",
        "characters" => chars,
        "selected_count" => selected
      }) do
    chars
    |> Enum.map(&%{entity_id: &1["entity_id"], display_name: &1["display_name"]})
    |> proposal_stream(MapSet.new())
    |> Stream.drop(selected)
    |> Stream.map(& &1.id)
  end

  defp capped_proposals(pairs, limit) do
    Enum.reduce(pairs, {[], [], 0}, fn pair, {accepted, skipped, count} ->
      cond do
        count < limit -> {[pair | accepted], skipped, count + 1}
        length(skipped) < 32 -> {accepted, [pair.id | skipped], count + 1}
        true -> {accepted, skipped, count + 1}
      end
    end)
  end

  # Names are indexes for proposal discovery, never entity identities. Enumerate
  # matching buckets lazily so the dispatch cap does not retain every pair record.
  defp proposal_stream(characters, co_occurrences) do
    buckets =
      characters
      |> Enum.group_by(&String.upcase(String.trim(&1.display_name)))
      |> Enum.sort_by(&elem(&1, 0))

    matching_buckets =
      buckets
      |> pair_combinations()
      |> Enum.filter(fn {{_, left}, {_, right}} ->
        evaluate_pair_hypothesis(hd(left), hd(right), MapSet.new()) != :ignore
      end)

    representatives =
      Stream.map(matching_buckets, fn {{_, left}, {_, right}} -> {hd(left), hd(right)} end)

    neighbors =
      Stream.flat_map(buckets, fn {_, members} ->
        members |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> {a, b} end)
      end)

    cross_remaining =
      Stream.flat_map(matching_buckets, fn {{_, left}, {_, right}} ->
        left |> Stream.flat_map(fn a -> Stream.map(right, &{a, &1}) end) |> Stream.drop(1)
      end)

    same_remaining = Stream.flat_map(buckets, fn {_, members} -> pair_stream(members) end)

    [representatives, neighbors, cross_remaining, same_remaining]
    |> Stream.concat()
    |> Stream.map(fn {a, b} ->
      {:candidate, pair} = evaluate_pair_hypothesis(a, b, co_occurrences)
      pair
    end)
  end

  # Adjacent same-label pairs were already proposed above; retain every other
  # matching obligation in accounting without retaining its full record.
  defp pair_stream([]), do: []

  defp pair_stream([head | tail]),
    do:
      Stream.concat(
        Stream.map(Enum.drop(tail, 1), &{head, &1}),
        Stream.flat_map([tail], &pair_stream/1)
      )

  defp validate_identity_bindings(characters, occurrences) do
    ids = Enum.map(characters, &Map.get(&1, :entity_id))
    valid_ids = MapSet.new(ids)

    cond do
      Enum.any?(ids, &(not is_binary(&1) or &1 == "")) ->
        {:error, :missing_provisional_entity_id}

      length(ids) != MapSet.size(valid_ids) ->
        {:error, :duplicate_provisional_entity_id}

      Enum.any?(occurrences, &(not MapSet.member?(valid_ids, Map.get(&1, :entity_id)))) ->
        {:error, :unbound_character_occurrence}

      true ->
        :ok
    end
  end

  defp extract_characters_and_occurrences(context, inputs) do
    cond do
      is_map(inputs[:assemble_cast]) ->
        cast_data = inputs[:assemble_cast]
        {cast_data.characters, cast_data.occurrences}

      is_map(inputs[:cast]) ->
        cast_data = inputs[:cast]
        {cast_data.characters, cast_data.occurrences}

      is_map(context.artifacts[:assemble_cast]) ->
        cast_data = context.artifacts[:assemble_cast].data
        {cast_data.characters, cast_data.occurrences}

      is_map(context.artifacts[:cast]) ->
        cast_data = context.artifacts[:cast].data
        {cast_data.characters, cast_data.occurrences}

      true ->
        {[], []}
    end
  end

  defp build_co_occurrence_set(occurrences, _characters) do
    occurrences
    |> Enum.reject(&(Map.get(&1, :role) == :mentioned or is_nil(&1.scene_ordinal)))
    |> Enum.group_by(& &1.scene_ordinal, & &1.entity_id)
    |> Enum.reduce(MapSet.new(), fn {_scene, ids}, acc ->
      ids
      |> Enum.uniq()
      |> pair_combinations()
      |> Enum.reduce(acc, fn {a, b}, set -> MapSet.put(set, order_pair(a, b)) end)
    end)
  end

  @doc "Orders an ID or string pair canonically."
  def ordered_pair(a, b), do: order_pair(a, b)

  @doc "Resolves pair relationship from pair decisions and hypotheses."
  def resolve_pair_rel(pair, decisions), do: resolve_pair_relationship(pair, decisions)

  @doc "Builds constrained clusters from characters, identical pairs, and cannot-links."
  def build_clusters(characters, identical_pairs, cannot_links),
    do: build_constrained_clusters(characters, identical_pairs, cannot_links)

  defp order_pair(a, b) do
    if a <= b, do: {a, b}, else: {b, a}
  end

  defp pair_combinations([]), do: []
  defp pair_combinations([_]), do: []

  defp pair_combinations([head | tail]) do
    Enum.map(tail, &{head, &1}) ++ pair_combinations(tail)
  end

  defp evaluate_pair_hypothesis(c1, c2, co_occurrences) do
    name1 = c1.display_name
    name2 = c2.display_name

    u1 = String.upcase(String.trim(name1))
    u2 = String.upcase(String.trim(name2))

    co_occurring? = MapSet.member?(co_occurrences, order_pair(c1.entity_id, c2.entity_id))

    classify_and_build_candidate(u1, u2, c1, c2, name1, name2, co_occurring?)
  end

  defp classify_and_build_candidate(u1, u2, c1, c2, name1, name2, co_occurring?) do
    cond do
      u1 == u2 ->
        hyp = if(co_occurring?, do: :distinct_people, else: :identical)
        conf = if(co_occurring?, do: 0.90, else: 0.95)
        build_basic_candidate(u1, u2, c1, c2, hyp, co_occurring?, conf)

      numbered_role_variant?(u1, u2) ->
        build_basic_candidate(u1, u2, c1, c2, :distinct_people, co_occurring?, 0.95)

      temporal_version_pattern?(u1, u2) ->
        {base_name, version_name} = temporal_endpoints(u1, u2, name1, name2)
        build_temporal_candidate(u1, u2, c1, c2, base_name, version_name, co_occurring?)

      match_hyp = detect_name_match_hypothesis(u1, u2, co_occurring?) ->
        {hyp, conf} = match_hyp
        build_basic_candidate(u1, u2, c1, c2, hyp, co_occurring?, conf)

      true ->
        :ignore
    end
  end

  defp detect_name_match_hypothesis(u1, u2, co_occurring?) do
    cond do
      honorific_variant?(u1, u2) ->
        {if(co_occurring?, do: :family_relative, else: :alias_candidate), 0.88}

      token_containment?(u1, u2) ->
        {if(co_occurring?, do: :family_relative, else: :identical), 0.90}

      jaro_winkler(u1, u2) > 0.85 ->
        {:identical, 0.85}

      true ->
        nil
    end
  end

  defp jaro_winkler(left, right) do
    jaro = String.jaro_distance(left, right)

    prefix =
      Enum.zip(String.graphemes(left), String.graphemes(right))
      |> Enum.take(4)
      |> Enum.take_while(fn {a, b} -> a == b end)
      |> length()

    if jaro > 0.7, do: jaro + prefix * 0.1 * (1 - jaro), else: jaro
  end

  defp build_temporal_candidate(_u1, _u2, c1, c2, base_name, version_name, co_occurring?) do
    {:candidate,
     %{
       id: "pair:#{Fount.ID.hash(c1.entity_id <> "::" <> c2.entity_id)}",
       char_a: c1,
       char_b: c2,
       relationship_hypothesis: :temporal_version,
       base_name: base_name,
       version_name: version_name,
       co_occurring: co_occurring?,
       confidence_hint: 0.95
     }}
  end

  defp build_basic_candidate(_u1, _u2, c1, c2, hypothesis, co_occurring?, confidence) do
    {:candidate,
     %{
       id: "pair:#{Fount.ID.hash(c1.entity_id <> "::" <> c2.entity_id)}",
       char_a: c1,
       char_b: c2,
       relationship_hypothesis: hypothesis,
       co_occurring: co_occurring?,
       confidence_hint: confidence
     }}
  end

  defp numbered_role_variant?(u1, u2) do
    case {parse_numbered_role(u1), parse_numbered_role(u2)} do
      {{prefix1, suffix1}, {prefix2, suffix2}} ->
        prefix1 != "" and prefix1 == prefix2 and suffix1 != suffix2

      _ ->
        false
    end
  end

  defp parse_numbered_role(str) do
    case Regex.run(~r/^(.*?)(?:\s*#\s*([A-Za-z0-9]+)|\s+([0-9]+|[A-Za-z]))$/, str) do
      [_, prefix, suffix] when suffix != "" ->
        {String.trim(prefix), suffix}

      [_, prefix, "", suffix] ->
        {String.trim(prefix), suffix}

      _ ->
        nil
    end
  end

  defp strip_temporal_prefix(u) do
    cond do
      String.starts_with?(u, "YOUNG ") -> String.trim_leading(u, "YOUNG ")
      String.starts_with?(u, "OLD ") -> String.trim_leading(u, "OLD ")
      true -> nil
    end
  end

  defp temporal_version_pattern?(u1, u2) do
    strip_temporal_prefix(u1) == u2 or strip_temporal_prefix(u2) == u1
  end

  defp temporal_endpoints(u1, _u2, name1, name2) do
    if strip_temporal_prefix(u1) != nil do
      {name2, name1}
    else
      {name1, name2}
    end
  end

  defp honorific_variant?(u1, u2) do
    prefixes = [
      "DR. ",
      "DR ",
      "MR. ",
      "MR ",
      "MS. ",
      "MS ",
      "MRS. ",
      "MRS ",
      "OFFICER ",
      "AGENT ",
      "DETECTIVE "
    ]

    stripped1 = strip_prefixes(u1, prefixes)
    stripped2 = strip_prefixes(u2, prefixes)

    (stripped1 != u1 or stripped2 != u2) and
      (stripped1 == stripped2 or token_containment?(stripped1, stripped2))
  end

  defp strip_prefixes(str, prefixes) do
    Enum.reduce(prefixes, str, fn prefix, acc ->
      if String.starts_with?(acc, prefix), do: String.trim_leading(acc, prefix), else: acc
    end)
  end

  defp token_containment?(u1, u2) do
    tokens1 = String.split(u1, ~r/\s+/)
    tokens2 = String.split(u2, ~r/\s+/)

    set1 = MapSet.new(tokens1)
    set2 = MapSet.new(tokens2)

    (MapSet.subset?(set1, set2) or MapSet.subset?(set2, set1)) and
      MapSet.intersection(set1, set2) |> MapSet.size() > 0
  end

  # ============================================================================
  # System One Pack Callbacks
  # ============================================================================

  @impl Fount.Intelligence.Pipeline.StageHandler
  def packs(_context, inputs) do
    pairs = get_in(inputs, [:generate_pairs, :pairs]) || []

    # Emit 1 pack per candidate pair so each pack's id matches pair.id directly
    Enum.map(pairs, fn pair ->
      %{
        id: pair.id,
        pair: pair,
        candidates: [%{id: pair.id}],
        evidence_candidates: [pair_evidence(pair.char_a), pair_evidence(pair.char_b)],
        state: %{
          pair_id: pair.id,
          entity_id_a: pair.char_a.entity_id,
          entity_id_b: pair.char_b.entity_id,
          name_a: pair.char_a.display_name,
          name_b: pair.char_b.display_name,
          co_occurring: pair.co_occurring,
          relationship_hypothesis: pair.relationship_hypothesis,
          explicit_alias: Map.get(pair, :explicit_alias?, false),
          context_a: Map.get(pair.char_a, :identity_context, %{}),
          context_b: Map.get(pair.char_b, :identity_context, %{}),
          alias_context: Map.get(pair, :alias_context),
          evidence_a: pair.char_a.evidence,
          evidence_b: pair.char_b.evidence
        }
      }
    end)
  end

  defp pair_evidence(character) do
    %{id: character.entity_id, text: character.display_name, evidence: character.evidence}
  end

  @impl Fount.Intelligence.Pipeline.StageHandler
  def to_pack(pack, _context) do
    questions =
      if is_map(pack) and Map.has_key?(pack, :pair),
        do: Questions.Identity.pair_questions(pack.pair),
        else: Questions.Identity.prepared()

    {pack.state, questions}
  end

  # ============================================================================
  # Stage 3: Constrained Graph Assembly
  # ============================================================================

  @doc "Assembles canonical identities, alias sets, and temporal versions into character profiles."
  def assemble_identities(_context, inputs, _config) do
    gen_data = inputs[:generate_pairs] || %{}
    verify_data = inputs[:verify_pairs] || %{}

    characters = Map.get(gen_data, :characters, [])
    occurrences = Map.get(gen_data, :occurrences, [])
    pairs = Map.get(gen_data, :pairs, [])
    decisions = Map.get(verify_data, :decisions, %{})

    verified_pairs =
      Enum.map(pairs, fn pair ->
        Map.put(pair, :resolved_relationship, resolve_pair_relationship(pair, decisions))
      end)

    identical_pairs = Enum.filter(verified_pairs, &(&1.resolved_relationship == :identical))

    cannot_links =
      verified_pairs
      |> Enum.filter(fn pair ->
        pair.resolved_relationship in [:distinct_different, :family_relative, :temporal_version] or
          contradictory_answers?(pair, decisions)
      end)
      |> MapSet.new(&order_pair(&1.char_a.entity_id, &1.char_b.entity_id))

    {clusters, graph_conflicts} =
      build_constrained_clusters(characters, identical_pairs, cannot_links)

    answer_conflicts =
      verified_pairs
      |> Enum.filter(&contradictory_answers?(&1, decisions))
      |> Enum.map(fn pair ->
        %{
          reason: :contradictory_pair_answers,
          pair_id: pair.id,
          member_ids: Enum.sort([pair.char_a.entity_id, pair.char_b.entity_id]),
          decisions: Map.fetch!(decisions, pair.id)
        }
      end)

    conflicts = graph_conflicts ++ answer_conflicts

    # Map from old entity_id to canonical entity_id for remapping occurrences
    id_remap =
      Enum.reduce(clusters, %{}, fn cluster, acc ->
        Enum.reduce(cluster.member_ids, acc, &Map.put(&2, &1, cluster.entity_id))
      end)

    # Index canonical character entity_id by name
    name_to_entity_id =
      clusters
      |> Enum.flat_map(fn cluster ->
        Enum.map([cluster.display_name | cluster.aliases], &{&1, cluster.entity_id})
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.flat_map(fn
        {name, [id]} -> [{name, id}]
        _ -> []
      end)
      |> Map.new()

    # The relationship question establishes sameness across time, not direction.
    # Keep the two portrayals distinct and leave direction explicitly unresolved.
    temporal_links =
      verified_pairs
      |> Enum.filter(&(&1.resolved_relationship == :temporal_version))
      |> Enum.map(fn p ->
        %{
          char_a: p.char_a.display_name,
          char_b: p.char_b.display_name,
          entity_a: Map.fetch!(id_remap, p.char_a.entity_id),
          entity_b: Map.fetch!(id_remap, p.char_b.entity_id),
          direction: :unresolved,
          pair_id: p.id
        }
      end)

    # Family relative links
    family_links =
      verified_pairs
      |> Enum.filter(&(&1.resolved_relationship == :family_relative))
      |> Enum.map(fn p ->
        %{
          char_a: p.char_a.display_name,
          char_b: p.char_b.display_name,
          entity_a: Map.get(id_remap, p.char_a.entity_id, p.char_a.entity_id),
          entity_b: Map.get(id_remap, p.char_b.entity_id, p.char_b.entity_id)
        }
      end)

    unassessed_pairs = Map.get(gen_data, :unassessed_pairs, [])

    unresolved_pairs =
      Enum.filter(verified_pairs, fn pair ->
        pair.resolved_relationship in [:ambiguous, :temporal_version] or
          Enum.any?(graph_conflicts, fn conflict ->
            pair.char_a.entity_id in conflict.member_ids and
              pair.char_b.entity_id in conflict.member_ids
          end)
      end)
      |> Enum.map(& &1.id)

    unassessed_count = Map.get(gen_data, :unassessed_pairs_count, length(unassessed_pairs))

    complete_coverage =
      unresolved_pairs == [] and conflicts == [] and unassessed_count == 0

    result = %{
      canonical_characters: clusters,
      total_canonical_characters: length(clusters),
      name_to_entity_id: name_to_entity_id,
      id_remap: id_remap,
      temporal_version_links: temporal_links,
      family_relative_links: family_links,
      verified_pair_count: Enum.count(verified_pairs, &(&1.resolved_relationship != :ambiguous)),
      assessed_pair_count: Enum.count(pairs, &(map_size(Map.get(decisions, &1.id, %{})) > 0)),
      total_occurrences: length(occurrences),
      conflicts: conflicts,
      coverage: %{
        complete: complete_coverage,
        unresolved_pairs: unresolved_pairs,
        conflicts: conflicts,
        unassessed_pairs:
          Enum.map(unassessed_pairs, fn
            %{id: id} -> id
            id -> id
          end),
        unassessed_pairs_count: unassessed_count,
        unassessed_pairs_sampled: unassessed_count > length(unassessed_pairs),
        deferred_reason: if(unassessed_count > 0, do: "pair_proposal_limit"),
        proposal_inventory: Map.get(gen_data, :proposal_inventory),
        selected_pair_count: length(pairs),
        assessed_pair_count: Enum.count(pairs, &(map_size(Map.get(decisions, &1.id, %{})) > 0)),
        resolved_pair_count: length(pairs) - length(unresolved_pairs),
        unresolved_pair_count: length(unresolved_pairs),
        temporal_direction_unresolved: Enum.map(temporal_links, & &1.pair_id),
        temporal_version_links: temporal_links,
        total_pairs: Map.get(gen_data, :total_pairs, length(pairs) + unassessed_count)
      }
    }

    {:ok, result}
  end

  defp resolve_pair_relationship(pair, decisions) do
    pair_decisions = Map.get(decisions, pair.id, %{})

    same_person_dec =
      Map.get(pair_decisions, "same_person") || Map.get(pair_decisions, :same_person)

    relationship_dec =
      Map.get(pair_decisions, "relationship") || Map.get(pair_decisions, :relationship)

    same_person_ans = settled_answer(same_person_dec)
    rel_ans = settled_answer(relationship_dec)

    resolve_by_answers(same_person_ans, rel_ans)
  end

  defp contradictory_answers?(pair, decisions) do
    pair_decisions = Map.get(decisions, pair.id, %{})
    same = settled_answer(pair_decisions["same_person"] || pair_decisions[:same_person])
    rel = settled_answer(pair_decisions["relationship"] || pair_decisions[:relationship])

    case {same, rel} do
      {%{noul: n}, %{choice: choice}} when is_number(n) ->
        case normalize_choice_atom(choice) do
          relation when relation in [:identical, :temporal_version] -> n <= 0.15
          relation when relation in [:distinct_different, :family_relative] -> n >= 0.85
          _ -> false
        end

      _ ->
        false
    end
  end

  defp settled_answer(%{outcome: outcome, answer: answer})
       when outcome in [:act, :confident_yes, :confident_no], do: answer

  defp settled_answer(_), do: nil

  defp resolve_by_answers(%{noul: noul}, %{choice: choice}) when is_number(noul) do
    relationship = normalize_choice_atom(choice)

    case relationship do
      relation when relation in [:identical, :temporal_version] and noul >= 0.85 ->
        relation

      relation when relation in [:distinct_different, :family_relative] and noul <= 0.15 ->
        relation

      _ ->
        :ambiguous
    end
  end

  defp resolve_by_answers(_same_person_ans, _rel_ans), do: :ambiguous

  defp normalize_choice_atom(choice) when is_atom(choice) do
    case choice do
      :same_person -> :identical
      :distinct_people -> :distinct_different
      other -> other
    end
  end

  defp normalize_choice_atom(choice) when is_binary(choice) do
    case String.downcase(String.trim(choice)) do
      "identical" -> :identical
      "same_person" -> :identical
      "temporal_version" -> :temporal_version
      "family_relative" -> :family_relative
      "distinct_different" -> :distinct_different
      "distinct_people" -> :distinct_different
      _ -> :ambiguous
    end
  end

  defp normalize_choice_atom(_), do: :ambiguous

  defp build_constrained_clusters(characters, identical_pairs, cannot_link) do
    initial = Map.new(characters, &{&1.entity_id, %{canonical: &1, members: [&1]}})

    components =
      Enum.reduce(identical_pairs, initial, fn pair, comps ->
        a = Map.fetch!(comps, pair.char_a.entity_id)
        b = Map.fetch!(comps, pair.char_b.entity_id)

        if a.canonical.entity_id == b.canonical.entity_id,
          do: comps,
          else: apply_component_merge(a, b, comps)
      end)

    groups = components |> Map.values() |> Enum.uniq_by(& &1.canonical.entity_id)

    {safe_groups, conflicts} =
      Enum.reduce(groups, {[], []}, fn group, {safe, conflicts} ->
        member_ids = MapSet.new(group.members, & &1.entity_id)

        contradictions =
          cannot_link
          |> Enum.filter(fn {a, b} ->
            MapSet.member?(member_ids, a) and MapSet.member?(member_ids, b)
          end)
          |> Enum.sort()

        if contradictions == [] do
          {[group | safe], conflicts}
        else
          singles = Enum.map(group.members, &%{canonical: &1, members: [&1]})

          conflict = %{
            reason: :cannot_link_contradiction,
            member_ids: member_ids |> MapSet.to_list() |> Enum.sort(),
            cannot_links: contradictions
          }

          {singles ++ safe, [conflict | conflicts]}
        end
      end)

    clusters =
      safe_groups
      |> Enum.map(&format_canonical_cluster/1)
      |> Enum.sort_by(&{-&1.occurrence_count, &1.entity_id})

    {clusters, Enum.sort_by(conflicts, & &1.member_ids)}
  end

  defp apply_component_merge(comp_a, comp_b, comps) do
    merged_members = comp_a.members ++ comp_b.members
    primary = Enum.min_by(merged_members, &{-Map.get(&1, :occurrence_count, 1), &1.entity_id})

    new_comp = %{
      canonical: primary,
      members: merged_members
    }

    Enum.reduce(merged_members, comps, fn m, acc ->
      Map.put(acc, m.entity_id, new_comp)
    end)
  end

  defp format_canonical_cluster(comp) do
    primary = comp.canonical

    aliases =
      comp.members
      |> Enum.map(& &1.display_name)
      |> Enum.reject(&(&1 == primary.display_name))
      |> Enum.uniq()
      |> Enum.sort()

    total_count = Enum.sum(Enum.map(comp.members, &(Map.get(&1, :occurrence_count) || 1)))
    all_occ_ids = Enum.flat_map(comp.members, &(Map.get(&1, :occurrence_ids) || []))

    %{
      entity_id: primary.entity_id,
      member_ids: comp.members |> Enum.map(& &1.entity_id) |> Enum.sort(),
      display_name: primary.display_name,
      aliases: aliases,
      occurrence_count: total_count,
      occurrence_ids: Enum.sort(all_occ_ids),
      evidence: Map.get(primary, :evidence)
    }
  end
end
